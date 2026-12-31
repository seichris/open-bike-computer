#include "snapshot_lock.hpp"
#include "device_transfer_http.hpp"
#include <atomic>
#include "transfer_link_grace_policy.hpp"
#include "commit_boundary_policy.hpp"
#include "lifecycle_resource_event.hpp"
#include "renderer_stack_metrics.hpp"
#include "../ride_diagnostics/ride_diagnostics.hpp"
#include "../storage/storage.hpp"
#include "../firmware_maintenance/firmware_maintenance.hpp"
#include "../firmware_maintenance/firmware_maintenance_policy.hpp"
#include "../power_management/power_management.hpp"
#include "../ui_scheduler/ui_scheduler.hpp"
#include "device_transfer_http_limits.hpp"
#include "device_transfer_failure_policy.hpp"
#include "response_write_policy.hpp"

#include <algorithm>
#include <cerrno>
#include <cctype>
#include <cstdio>
#include <esp_heap_caps.h>
#include <esp_memory_utils.h>
#include <esp_system.h>
#include <new>

extern Storage storage;

namespace device_transfer {
namespace {

// Transfer protocol/TLS uses PSRAM. Wi-Fi driver mutations, OTA flash and
// durable map activation are delegated to one serialized internal owner.
constexpr uint32_t kTransferHttpWorkerStackBytes = 16384;
constexpr uint32_t kPsramHttpWorkerStackBytes = 16384;
constexpr uint32_t kLanConnectTimeoutMs = 6000;
constexpr uint32_t kLanConnectPollMs = 50;

static firmware_maintenance::policy::ResourceSnapshot resourceSnapshot() {
  return {
      static_cast<uint32_t>(heap_caps_get_free_size(
          MALLOC_CAP_INTERNAL | MALLOC_CAP_8BIT)),
      static_cast<uint32_t>(heap_caps_get_largest_free_block(
          MALLOC_CAP_INTERNAL | MALLOC_CAP_8BIT)),
      static_cast<uint32_t>(
          heap_caps_get_free_size(MALLOC_CAP_DMA | MALLOC_CAP_8BIT)),
      static_cast<uint32_t>(heap_caps_get_largest_free_block(
          MALLOC_CAP_DMA | MALLOC_CAP_8BIT)),
  };
}

static std::string trim(const std::string &value) {
  size_t begin = 0;
  while (begin < value.size() &&
         std::isspace(static_cast<unsigned char>(value[begin]))) {
    begin++;
  }
  size_t end = value.size();
  while (end > begin &&
         std::isspace(static_cast<unsigned char>(value[end - 1]))) {
    end--;
  }
  return value.substr(begin, end - begin);
}

static std::string lower(std::string value) {
  std::transform(value.begin(), value.end(), value.begin(), [](unsigned char c) {
    return static_cast<char>(std::tolower(c));
  });
  return value;
}

static bool constantTimeEqual(const std::string &left,
                              const std::string &right) {
  const size_t maximumLength = std::max(left.size(), right.size());
  size_t difference = left.size() ^ right.size();
  for (size_t index = 0; index < maximumLength; ++index) {
    const unsigned char leftByte =
        index < left.size() ? static_cast<unsigned char>(left[index]) : 0;
    const unsigned char rightByte =
        index < right.size() ? static_cast<unsigned char>(right[index]) : 0;
    difference |= leftByte ^ rightByte;
  }
  return difference == 0;
}

static const char *httpReason(int status) {
  switch (status) {
  case 200:
    return "OK";
  case 202:
    return "Accepted";
  case 204:
    return "No Content";
  case 400:
    return "Bad Request";
  case 401:
    return "Unauthorized";
  case 403:
    return "Forbidden";
  case 404:
    return "Not Found";
  case 408:
    return "Request Timeout";
  case 409:
    return "Conflict";
  case 413:
    return "Payload Too Large";
  case 415:
    return "Unsupported Media Type";
  case 426:
    return "Upgrade Required";
  case 429:
    return "Too Many Requests";
  case 431:
    return "Request Header Fields Too Large";
  case 503:
    return "Service Unavailable";
  default:
    return "Internal Server Error";
  }
}

enum class ReadLineResult { Complete, Timeout, TooLarge, Disconnected };

static ReadLineResult readLine(TransferClient &client, std::string &line,
                               HttpHeaderBudget &budget,
                               uint32_t requestStartedMs,
                               uint32_t timeoutMs =
                                   HTTP_REQUEST_HEADER_TIMEOUT_MS) {
  line.clear();
  while (millis() - requestStartedMs < timeoutMs) {
    while (client.available()) {
      const int raw = client.read();
      if (raw < 0)
        break;
      const char c = static_cast<char>(raw);
      if (c == '\r') {
        if (!budget.acceptDelimiterByte())
          return ReadLineResult::TooLarge;
        continue;
      }
      if (c == '\n') {
        if (!budget.acceptDelimiterByte() || !budget.finishLine())
          return ReadLineResult::TooLarge;
        return ReadLineResult::Complete;
      }
      if (!budget.acceptDataByte())
        return ReadLineResult::TooLarge;
      line.push_back(c);
    }
    if (!client.connected() && client.available() <= 0)
      return ReadLineResult::Disconnected;
    delay(1);
  }
  return ReadLineResult::Timeout;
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

constexpr uint32_t kHttpResponseCloseTimeoutMs = 5000;

static bool writeHttpResponse(TransferClient &client, const std::string &response) {
  if (response.empty())
    return false;
  return writeHttpBytes(client,
                        reinterpret_cast<const uint8_t *>(response.data()),
                        response.size());
}

static bool finishHttpResponse(TransferClient &client, uint32_t timeoutMs) {
  return client.finishResponse(timeoutMs);
}

} // namespace

void HttpTransferServer::configure(HttpRequestHandler *handler, uint16_t port,
                                   std::string apSsid) {
  configure(port, std::move(apSsid));
  registerHandler("/", handler);
}

void HttpTransferServer::configure(uint16_t port, std::string apSsid) {
  port_ = port;
  if (!apSsid.empty())
    apSsid_ = std::move(apSsid);
  server_ = WiFiServer(port_);
  if (stateMutex_ == nullptr)
    stateMutex_ = xSemaphoreCreateMutex();
  if (tlsIdentityMutex_ == nullptr)
    tlsIdentityMutex_ = xSemaphoreCreateMutex();
  const bool locksReady =
      stateMutex_ != nullptr && tlsIdentityMutex_ != nullptr;
  const bool identityReady = locksReady && tlsIdentityStore_.begin();
  configured_ = locksReady && identityReady;
  if (!configured_) {
    if (!locksReady) {
      rememberError("transfer_mutex",
                    "could not allocate transfer state lock");
    } else if (!identityReady) {
      rememberError(tlsIdentityStore_.lastError(),
                    "device TLS identity is unavailable");
    }
  }
}

void HttpTransferServer::setStatusChangedCallback(
    StatusChangedCallback callback) {
  lockState();
  statusChangedCallback_ = callback;
  unlockState();
}

void HttpTransferServer::setNetworkOperationOwner(
    NetworkOperationOwner *owner) {
  lockState();
  networkOperationOwner_ = owner;
  unlockState();
}

bool HttpTransferServer::runOnInternalStack(void (*call)(void *),
                                            void *context) {
  // The call may take this lock itself, e.g. through request authorization.
  lockState();
  NetworkOperationOwner *owner = networkOperationOwner_;
  unlockState();
  return call != nullptr && owner != nullptr &&
         owner->runOnInternalStack(call, context);
}

bool HttpTransferServer::registerHandler(std::string pathPrefix,
                                         HttpRequestHandler *handler) {
  if (handler == nullptr || pathPrefix.empty())
    return false;
  for (size_t i = 0; i < handlerCount_; ++i) {
    if (handlers_[i].pathPrefix == pathPrefix) {
      handlers_[i].handler = handler;
      return true;
    }
  }
  if (handlerCount_ >= handlers_.size())
    return false;
  handlers_[handlerCount_++] = {std::move(pathPrefix), handler};
  return true;
}

bool HttpTransferServer::setEnabled(bool enabled) {
  return setEnabled(enabled, enabled ? mode_ : "");
}

bool HttpTransferServer::setPreferredNetwork(
    const LanCredentials &credentials) {
  if (!validLanCredentials(credentials))
    return false;
  lockState();
  if (enabled_) {
    unlockState();
    return false;
  }
  preferredNetwork_ = credentials;
  requestedHotspotFallbackReason_.clear();
  unlockState();
  return true;
}

bool HttpTransferServer::forceHotspotFallbackAfterEndpointFailure() {
  lockState();
  if (enabled_) {
    unlockState();
    return false;
  }
  preferredNetwork_ = {};
  requestedHotspotFallbackReason_ = "endpoint_unreachable";
  unlockState();
  return true;
}

void HttpTransferServer::clearPreferredNetwork() {
  lockState();
  if (!enabled_) {
    preferredNetwork_ = {};
    requestedHotspotFallbackReason_.clear();
  }
  unlockState();
}

bool HttpTransferServer::bindAuthenticatedBleSession(uint64_t sessionId) {
  if (sessionId == 0)
    return false;
  lockState();
  switch (transfer_link_grace_policy::rebind(enabled_, bleLinkGraceActive_,
                                             authenticatedBleSessionId_,
                                             sessionId)) {
  case transfer_link_grace_policy::Rebind::Reject:
    rememberError("ble_session_changed", "BLE owner changed");
    unlockState();
    return false;
  case transfer_link_grace_policy::Rebind::Keep:
    break;
  case transfer_link_grace_policy::Rebind::Adopt:
    // The owner is back inside the grace window: the token, the generation
    // and any in-flight request stay valid on the new BLE session.
    authenticatedBleSessionId_ = sessionId;
    bleLinkGraceActive_ = false;
    bleLinkGraceDeadlineMs_ = 0;
    bleLinkGraceLossMs_ = 0;
    break;
  case transfer_link_grace_policy::Rebind::Rotate:
    authenticatedBleSessionId_ = sessionId;
    if (enabled_ && sessionToken_.empty())
      sessionToken_ = generateSessionToken();
    transferGeneration_ = nextHttpTransferGeneration(transferGeneration_);
    break;
  }
  unlockState();
  return true;
}

transfer_link_grace_policy::LinkLoss
HttpTransferServer::suspendOwnerBleSessionForLinkLoss(uint32_t nowMs,
                                                      bool linkWasAuthenticated,
                                                      bool firmwareRequested) {
  lockState();
  const bool starts =
      !bleLinkGraceActive_ &&
      transfer_link_grace_policy::startsGrace(
          enabled_, authenticatedBleSessionId_, commitBoundary_.active(),
          false, mode_, linkWasAuthenticated, firmwareRequested);
  const transfer_link_grace_policy::LinkLoss result =
      transfer_link_grace_policy::linkLoss(bleLinkGraceActive_, starts);
  if (result == transfer_link_grace_policy::LinkLoss::Started) {
    bleLinkGraceActive_ = true;
    bleLinkGraceDeadlineMs_ = nowMs + transfer_link_grace_policy::graceMs;
    bleLinkGraceLossMs_ = nowMs;
  }
  unlockState();
  return result;
}

bool HttpTransferServer::bleLinkGraceActive() const {
  lockState();
  const bool active = bleLinkGraceActive_;
  unlockState();
  return active;
}

uint32_t HttpTransferServer::extendBleLinkGraceForLink(uint32_t nowMs) {
  lockState();
  uint32_t remainingMs = 0;
  // An expired window waits for process() to tear the session down; a link
  // arriving in that gap must not revive it.
  if (bleLinkGraceActive_ &&
      !transfer_link_grace_policy::graceExpired(nowMs,
                                                bleLinkGraceDeadlineMs_)) {
    bleLinkGraceDeadlineMs_ = transfer_link_grace_policy::extendedDeadlineMs(
        nowMs, bleLinkGraceLossMs_, bleLinkGraceDeadlineMs_);
    remainingMs = transfer_link_grace_policy::isAfter(bleLinkGraceDeadlineMs_,
                                                      nowMs)
                      ? bleLinkGraceDeadlineMs_ - nowMs
                      : 0;
  }
  unlockState();
  return remainingMs;
}

uint32_t HttpTransferServer::bleLinkGraceElapsedMs(uint32_t nowMs) const {
  lockState();
  const uint32_t elapsedMs =
      bleLinkGraceActive_ ? nowMs - bleLinkGraceLossMs_ : 0;
  unlockState();
  return elapsedMs;
}

bool HttpTransferServer::expireBleLinkGraceIfDue(uint32_t nowMs) {
  lockState();
  const bool due =
      bleLinkGraceActive_ &&
      transfer_link_grace_policy::graceExpired(nowMs, bleLinkGraceDeadlineMs_);
  if (due) {
    bleLinkGraceActive_ = false;
    bleLinkGraceDeadlineMs_ = 0;
    bleLinkGraceLossMs_ = 0;
  }
  unlockState();
  if (due)
    clearAuthenticatedBleSession();
  return due;
}

bool HttpTransferServer::isSessionEnabled() const {
  lockState();
  const bool enabled = enabled_;
  unlockState();
  return enabled;
}

TransferActivity HttpTransferServer::activity() const {
  lockState();
  SnapshotLock stateLock([this] { unlockState(); });
  return {enabled_, mode_, !lastErrorCode_.empty(), errorSequence_,
          lastUsefulTrafficMs_, requestInProgress_ && currentRequestAuthorized_};
}

SessionStart HttpTransferServer::sessionStart(SessionReady &ready) const {
  lockState();
  const bool enabled = enabled_;
  const bool listening = sessionListening_;
  const bool hotspot = startedAp_;
  NetworkOperationOwner *networkOwner = networkOperationOwner_;
  ready.port = port_;
  ready.transferGeneration = transferGeneration_;
  ready.sessionToken = sessionToken_;
  ready.ssid = hotspot ? apSsid_ : "";
  ready.passphrase = hotspot ? apPassphrase_ : "";
  unlockState();
  if (!enabled)
    return SessionStart::Stopped;
  if (!listening || networkOwner == nullptr)
    return SessionStart::Starting;
  ready.transport =
      hotspot ? SessionTransport::Hotspot : SessionTransport::Lan;
  const IPAddress address(hotspot ? networkOwner->accessPointIPAddress()
                                  : networkOwner->stationIPAddress());
  for (size_t index = 0; index < ready.address.size(); ++index)
    ready.address[index] = address[index];
  lockTlsIdentity();
  ready.tlsCertificateSha256 = tlsIdentityStore_.active().certificateSha256;
  ready.tlsIdentityVersion = tlsIdentityStore_.active().version;
  unlockTlsIdentity();
  // The same values status() reports for a session with a valid identity.
  ready.secureTransferV1 =
      ready.tlsIdentityVersion != 0 &&
      validTlsCertificateSha256(ready.tlsCertificateSha256);
  ready.signedMapStreamV1 = true;
  ready.legacyArchiveDisabled = true;
  return SessionStart::Ready;
}

bool HttpTransferServer::suspendFirmwareAuthenticatedBleSession() {
  lockState();
  if (!enabled_ || commitBoundary_.active()) {
    unlockState();
    return false;
  }
  authenticatedBleSessionId_ = 0;
  bleLinkGraceActive_ = false;
  bleLinkGraceDeadlineMs_ = 0;
  bleLinkGraceLossMs_ = 0;
  sessionToken_.clear();
  currentRequestAuthorized_ = false;
  transferGeneration_ = nextHttpTransferGeneration(transferGeneration_);
  interruptActiveClientLocked();
  unlockState();
  return true;
}

void HttpTransferServer::clearAuthenticatedBleSession() {
  lockState();
  const bool hadBinding = authenticatedBleSessionId_ != 0;
  const bool wasEnabled = enabled_;
  const bool commitInProgress = commitBoundary_.active();
  authenticatedBleSessionId_ = 0;
  bleLinkGraceActive_ = false;
  bleLinkGraceDeadlineMs_ = 0;
  bleLinkGraceLossMs_ = 0;
  if (commitInProgress) {
    // The authenticated request already crossed the serialized activation
    // boundary. A coincident BLE disconnect must not interrupt boot selection
    // or its response/reboot path; no later request can be admitted because
    // the BLE binding has still been cleared.
    unlockState();
    return;
  }
  armWorkerRetirementLocked();
  enabled_ = false;
  sessionToken_.clear();
  apPassphrase_.clear();
  preferredNetwork_ = {};
  requestedHotspotFallbackReason_.clear();
  currentRequestAuthorized_ = false;
  if (hadBinding || wasEnabled)
    transferGeneration_ = nextHttpTransferGeneration(transferGeneration_);
  interruptActiveClientLocked();
  unlockState();
  if (wasEnabled)
    server_.stop();
}

bool HttpTransferServer::prepareTlsIdentityRotation() {
  lockState();
  const uint64_t bleSessionId = authenticatedBleSessionId_;
  const bool allowed = !enabled_ && bleSessionId != 0;
  unlockState();
  if (!allowed)
    return false;
  lockTlsIdentity();
  const bool prepared = tlsIdentityStore_.prepareRotation();
  unlockTlsIdentity();
  if (!prepared)
    return false;
  lockState();
  const bool stillAllowed = !enabled_ && authenticatedBleSessionId_ == bleSessionId;
  unlockState();
  if (!stillAllowed) {
    lockTlsIdentity();
    tlsIdentityStore_.cancelRotation();
    unlockTlsIdentity();
    return false;
  }
  return true;
}

bool HttpTransferServer::commitTlsIdentityRotation(
    const std::string &expectedCertificateSha256) {
  lockState();
  const bool allowed = !enabled_ && authenticatedBleSessionId_ != 0;
  unlockState();
  if (!allowed)
    return false;
  lockTlsIdentity();
  const bool committed =
      tlsIdentityStore_.commitRotation(expectedCertificateSha256);
  unlockTlsIdentity();
  return committed;
}

bool HttpTransferServer::cancelTlsIdentityRotation() {
  lockState();
  const bool allowed = !enabled_ && authenticatedBleSessionId_ != 0;
  unlockState();
  if (!allowed)
    return false;
  lockTlsIdentity();
  const bool cancelled = tlsIdentityStore_.cancelRotation();
  unlockTlsIdentity();
  return cancelled;
}

bool HttpTransferServer::setEnabled(bool enabled, std::string mode) {
  // Exit drains the last BLE response. Do not start a replacement worker
  // during that window, even if another enter command arrives.
  if (enabled && firmware_maintenance::active() && firmware_maintenance::exitRequested())
    return false;
  lockState();
  const bool configured = configured_;
  const bool wasEnabled = enabled_;
  const std::string previousMode = mode_;
  const std::string previousSessionToken = sessionToken_;
  const uint64_t authenticatedBleSessionId = authenticatedBleSessionId_;
  unlockState();
  const std::string requestedMode = mode;

  if (!configured || handlerCount_ == 0) {
    lockState();
    rememberError("not_configured", "device transfer server is not configured");
    unlockState();
    return false;
  }
  if (enabled && authenticatedBleSessionId == 0) {
    lockState();
    rememberError("ble_authentication_required",
                  "an authenticated owner BLE session is required");
    unlockState();
    return false;
  }
  lockTlsIdentity();
  const bool tlsIdentityValid = tlsIdentityStore_.active().valid();
  unlockTlsIdentity();
  if (enabled && !tlsIdentityValid) {
    lockState();
    rememberError("tls_identity_invalid",
                  "device TLS identity is unavailable");
    unlockState();
    return false;
  }
  if (enabled && wasEnabled && previousMode != requestedMode) {
    lockState();
    rememberError("transfer_busy", "another transfer mode is active");
    unlockState();
    return false;
  }
  if (enabled && !wasEnabled && requestedMode == "firmware" &&
      firmware_maintenance::active()) {
    const firmware_maintenance::policy::ResourceAdmission admission =
        firmware_maintenance::policy::admit(
            firmware_maintenance::policy::ResourcePhase::BeforeWorker,
            resourceSnapshot());
    if (admission !=
        firmware_maintenance::policy::ResourceAdmission::Admitted) {
      firmware_maintenance::setStage(firmware_maintenance::Stage::Failed);
      setLastError(
          firmware_maintenance::policy::resourceAdmissionCode(admission),
          "maintenance resource admission failed before worker creation");
      return false;
    }
  }

  // A prior mode can revoke the service while its worker is still unwinding
  // an HTTP request. Do not publish a new enabled session until that task has
  // cleared its handle; otherwise a stale handle snapshot can suppress the
  // replacement worker and leave an advertised service with no listener.
  if (enabled && !wasEnabled && !pollWorkerStopped()) {
    lockState();
    rememberError("http_worker_stopping",
                  "previous transfer HTTP worker is still stopping");
    unlockState();
    return false;
  }
  bool acquiredPowerLock = false;
  if (enabled && !wasEnabled) {
    if (!power_management::acquire(
            power_management::LockDomain::Transfer)) {
      lockState();
      rememberError("power_lock", "could not protect transfer from light sleep");
      unlockState();
      return false;
    }
    acquiredPowerLock = true;
  }
  if (!enabled && wasEnabled) {
    lockState();
    const bool commitInProgress = commitBoundary_.active();
    if (!commit_boundary_policy::cancellationAllowed(commitInProgress)) {
      unlockState();
      setLastError("commit_in_progress",
                   "firmware activation has crossed the commit boundary");
      return false;
    }
    // Keep the lock from the grant check through generation revocation.
    // Revoke the request generation before stopping the listener/AP. Network
    // teardown can take long enough for a nearly complete handler to advance;
    // it must observe cancellation before it can publish or activate anything.
    armWorkerRetirementLocked();
    enabled_ = false;
    mode_.clear();
    apPassphrase_.clear();
    hotspotFallback_ = false;
    hotspotFallbackReason_.clear();
    preferredNetwork_ = {};
    requestedHotspotFallbackReason_.clear();
    sessionToken_.clear();
    transferGeneration_ = nextHttpTransferGeneration(transferGeneration_);
    interruptActiveClientLocked();
    unlockState();
    server_.stop();
  }
  if (enabled || !wasEnabled) {
    lockState();
    if ((enabled && commitBoundary_.admissionClosed()) ||
        (!enabled && commitBoundary_.active())) {
      unlockState();
      if (acquiredPowerLock)
        power_management::release(power_management::LockDomain::Transfer);
      return false;
    }
    const bool transferBoundary = enabled_ != enabled ||
                                  (enabled && mode_ != mode);
    enabled_ = enabled;
    mode_ = enabled ? std::move(mode) : "";
    if (enabled) {
      if (!wasEnabled || previousMode != mode_ || previousSessionToken.empty()) {
        sessionToken_ = generateSessionToken();
        apPassphrase_ = generateSessionToken().substr(0, 24);
      }
      if (!wasEnabled) {
        resourceCycle_ = nextHttpTransferGeneration(resourceCycle_);
        resourceSample_ = 0;
        workerStackHighWaterBytes_ = 0;
        workerStackSampleAvailable_ = false;
        std::snprintf(resourceMode_, sizeof(resourceMode_), "%s",
                      lifecycle_resources::modeName(requestedMode.c_str()));
        resourceOperation_[0] = '\0';
        lastTransferFailure_ = {};
        networkStart_ = {};
        if (requestedMode != "debug" && requestedMode != "diagnostics")
          preferredNetwork_ = {};
#if defined(BICINO_SIMULATOR_MAP_LAN) && BICINO_SIMULATOR_MAP_LAN
        if (requestedMode == "map")
          preferredNetwork_ = {"Bicino-Sim", ""};
#endif
        startedAp_ = false;
        startedStation_ = false;
        sessionListening_ = false;
        hotspotFallback_ = false;
        hotspotFallbackReason_.clear();
        networkTransport_ = "starting";
        networkSsid_ = preferredNetwork_.ssid;
      }
    } else {
      apPassphrase_.clear();
      sessionToken_.clear();
      // Already disabled. Any staged network belongs to the next entry.
    }
    if (transferBoundary) {
      transferGeneration_ = nextHttpTransferGeneration(transferGeneration_);
      lastUsefulTrafficMs_ = millis();
    }
    unlockState();
  }
  if (firmware_maintenance::active()) {
    firmware_maintenance::setStage(
        enabled ? firmware_maintenance::Stage::NetworkStarting
                : firmware_maintenance::Stage::Cancelling);
  }

  if (enabled && !wasEnabled) {
    observeResources("transfer_entry");
    TaskHandle_t worker = nullptr;
    const bool workerStackInPsram =
        !storage.hasInternalFallbackMounted() &&
        (requestedMode == "debug" || requestedMode == "diagnostics" ||
         requestedMode == "map" || requestedMode == "firmware");
    const uint32_t workerStackBytes =
        workerStackInPsram ? kPsramHttpWorkerStackBytes
                           : kTransferHttpWorkerStackBytes;
    // Map activation and OTA flash are dispatched to the internal owner.
    // FFat diagnostics reads still reach flash here and may disable cache.
    // Keep that worker's stack internal; removable-SD sessions use PSRAM.
    const UBaseType_t workerStackCaps =
        workerStackInPsram
            ? static_cast<UBaseType_t>(MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT)
            : static_cast<UBaseType_t>(MALLOC_CAP_INTERNAL | MALLOC_CAP_8BIT);
    // Publish the worker handle and persistent power-lock ownership before the
    // new task can observe state. Holding the mutex across xTaskCreate makes
    // an immediately scheduled worker wait until both fields are coherent.
    lockState();
    workerStopped_ = false;
    const BaseType_t created = xTaskCreateWithCaps(
        workerTaskThunk, "device_http", workerStackBytes, this, 1, &worker,
        workerStackCaps);
    if (created == pdPASS) {
      workerTask_ = worker;
      powerLockHeld_ = acquiredPowerLock;
    }
    unlockState();
    Serial.printf(
        "DEVICE_TRANSFER_HTTP: worker create result=%ld handle=%p "
        "stack_bytes=%u stack_caps=%s free_heap=%u\n",
        static_cast<long>(created), static_cast<void *>(worker),
        static_cast<unsigned>(workerStackBytes),
        workerStackInPsram ? "psram" : "internal",
        static_cast<unsigned>(ESP.getFreeHeap()));
    if (created != pdPASS) {
      server_.stop();
      lockState();
      enabled_ = false;
      startedAp_ = false;
      startedStation_ = false;
      hotspotFallback_ = false;
      hotspotFallbackReason_.clear();
      networkTransport_.clear();
      networkSsid_.clear();
      preferredNetwork_ = {};
      requestedHotspotFallbackReason_.clear();
      mode_.clear();
      apPassphrase_.clear();
      sessionToken_.clear();
      rememberError("http_worker", "could not start transfer HTTP worker");
      unlockState();
      if (acquiredPowerLock) {
        power_management::release(power_management::LockDomain::Transfer);
      }
      if (firmware_maintenance::active())
        firmware_maintenance::setStage(firmware_maintenance::Stage::Failed);
      observeResources("worker_failed");
      signalStatusChanged();
      return false;
    }
  }
  observeResources(enabled ? "worker_created" : "disabled");
  signalStatusChanged();
  return true;
}

void HttpTransferServer::setLastError(const std::string &code,
                                      const std::string &message) {
  lockState();
  rememberError(code, message);
  unlockState();
  signalStatusChanged();
}

void HttpTransferServer::noteStatusChanged(const char *resourcePhase) {
  observeResources(resourcePhase);
  signalStatusChanged();
}

void HttpTransferServer::sampleResources(const char *resourcePhase) {
  observeResources(resourcePhase);
}

void HttpTransferServer::armWorkerRetirementLocked() {
  // Idempotent disables must not restart the deadline. The deadline reports a
  // slow client, never permission to delete a running task or reuse its slot.
  if (!enabled_ || !workerTask_) return;
  workerStopStartedMs_ = millis();
  workerStopDebug_ = mode_ == "debug";
  workerStopTimeoutMs_ = (workerStopDebug_ || mode_ == "diagnostics" ||
                          mode_ == "firmware") ? 5500U : 2000U;
}

bool HttpTransferServer::workerRetiring() const {
  lockState();
  const bool pending = !enabled_ && workerTask_ != nullptr;
  unlockState();
  return pending;
}

void HttpTransferServer::process() {
  uint32_t stackMarker = 0;
  if (!esp_ptr_internal(&stackMarker))
    return;
  lockState();
  const TaskHandle_t worker = workerTask_;
  if (worker == nullptr || !workerStopped_ ||
      worker == xTaskGetCurrentTaskHandle()) {
    const bool overdue = worker && !enabled_ && !workerStopped_ &&
        workerStopTimeoutMs_ && millis() - workerStopStartedMs_ >= workerStopTimeoutMs_;
    const bool debug = workerStopDebug_;
    if (overdue) workerStopTimeoutMs_ = 0;
    unlockState();
    if (overdue)
      setLastError(debug ? "remote_debug_worker_stopping" : "http_worker_stopping",
                   "previous transfer HTTP worker is still stopping");
    return;
  }
  // The worker has returned from all transport/network cleanup and will only
  // park. Reclaim it from this internal owner stack: self deletion creates an
  // SDK helper with configMINIMAL_STACK_SIZE, which crashed on the bench.
  vTaskDeleteWithCaps(worker);
  workerTask_ = nullptr;
  workerStopped_ = false;
  workerStopTimeoutMs_ = 0;
  unlockState();
  observeResources("worker_reclaimed");
  signalStatusChanged();
}

bool HttpTransferServer::startNetwork() {
  readinessSamples_ = 0;
  readinessObserved_ = false;
  lastReadinessPollMs_ = 0;
  acceptedClients_ = tlsSucceeded_ = tlsFailed_ = 0;
  listenerReady_ = false;
  lockState();
  // Revocation can beat the worker's first timeslice. Only an enabled
  // worker owns the staged credentials and endpoint fallback reason.
  if (!enabled_) {
    unlockState();
    return false;
  }
  readinessGeneration_ = transferGeneration_;
  NetworkOperationOwner *networkOwner = networkOperationOwner_;
  const LanCredentials preferredNetwork = preferredNetwork_;
  preferredNetwork_ = {};
  const std::string requestedHotspotFallbackReason =
      requestedHotspotFallbackReason_;
  requestedHotspotFallbackReason_.clear();
  const std::string apSsid = apSsid_;
  const std::string apPassphrase = apPassphrase_;
  const std::string mode = mode_;
  unlockState();
  if (networkOwner == nullptr) {
    setLastError("network_owner_unavailable",
                 "internal network operation owner is unavailable");
    return false;
  }

  const bool preferLan = validLanCredentials(preferredNetwork);
  if (preferLan) {
    lockState();
    networkTransport_ = "connecting";
    networkSsid_ = preferredNetwork.ssid;
    unlockState();

    observeResources("before_wifi_station");
    const NetworkStartResult stationStart = networkOwner->startStationDetailed(
        preferredNetwork.ssid, preferredNetwork.password);
    lockState();
    networkStart_ = stationStart;
    unlockState();
    observeResources("after_wifi_station");
    observeNetwork("station_start_returned", true);
    if (!stationStart.ok()) {
      char message[300] = {};
      std::snprintf(message, sizeof(message),
                    "Wi-Fi station startup failed at %s (esp=%ld, internal=%lu/%lu to %lu/%lu, DMA=%lu/%lu to %lu/%lu).",
                    networkStartCode(stationStart.failedStep),
                    static_cast<long>(stationStart.espError),
                    static_cast<unsigned long>(stationStart.before.internalFree),
                    static_cast<unsigned long>(stationStart.before.internalLargest),
                    static_cast<unsigned long>(stationStart.after.internalFree),
                    static_cast<unsigned long>(stationStart.after.internalLargest),
                    static_cast<unsigned long>(stationStart.before.dmaFree),
                    static_cast<unsigned long>(stationStart.before.dmaLargest),
                    static_cast<unsigned long>(stationStart.after.dmaFree),
                    static_cast<unsigned long>(stationStart.after.dmaLargest));
      setLastError(networkStartCode(stationStart.failedStep), message);
      Serial.printf("DEVICE_TRANSFER_HTTP: %s\n", message);
      return false;
    }
    const uint32_t started = millis();
    while (millis() - started < kLanConnectTimeoutMs) {
      lockState();
      const bool stillEnabled = enabled_;
      unlockState();
      if (!stillEnabled) {
        (void)networkOwner->disconnectStation(true);
        return false;
      }
      observeNetwork("station_connecting");
      if (networkOwner->stationState() == StationState::Connected && networkOwner->stationIPAddress() != 0) {
        lockState();
        startedStation_ = true;
        networkTransport_ = "lan";
        networkSsid_ = preferredNetwork.ssid;
        unlockState();
        Serial.printf(
            "DEVICE_TRANSFER_HTTP: joined LAN ssid_bytes=%u ip=%s\n",
            static_cast<unsigned>(preferredNetwork.ssid.size()),
            IPAddress(networkOwner->stationIPAddress()).toString().c_str());
        break;
      }
      vTaskDelay(pdMS_TO_TICKS(kLanConnectPollMs));
    }
  }

  lockState();
  const bool lanReady = startedStation_;
  const bool stillEnabled = enabled_;
  unlockState();
  if (!stillEnabled) {
    (void)networkOwner->disconnectStation(true);
    return false;
  }

  if (!lanReady) {
#if defined(BICINO_SIMULATOR_MAP_LAN) && BICINO_SIMULATOR_MAP_LAN
    if (mode == "map") {
      setLastError("simulator_lan_unavailable", "The emulator's Bicino-Sim virtual network is unavailable");
      return false;
    }
#endif
    std::string fallbackReason = requestedHotspotFallbackReason;
    if (preferLan) {
      const StationState stationStatus = networkOwner->stationState();
      fallbackReason = lanFallbackReasonForStatus(
          static_cast<int>(stationStatus), static_cast<int>(StationState::NoSSID),
          static_cast<int>(StationState::AuthenticationFailed));
      if (!networkOwner->disconnectStation(true)) {
        setLastError("wifi_station_stop",
                     "could not stop transfer Wi-Fi station safely");
        return false;
      }
      vTaskDelay(pdMS_TO_TICKS(50));
    }
    observeResources("before_wifi_ap");
    const NetworkStartResult apStart =
        networkOwner->startAccessPointDetailed(apSsid, apPassphrase);
    lockState();
    networkStart_ = apStart;
    unlockState();
    observeResources("after_wifi_ap");
    observeNetwork("ap_start_returned", true);
    if (!apStart.ok()) {
      char message[300] = {};
      std::snprintf(message, sizeof(message),
                    "Wi-Fi startup failed at %s (esp=%ld, internal=%lu/%lu to %lu/%lu, DMA=%lu/%lu to %lu/%lu).",
                    networkStartCode(apStart.failedStep),
                    static_cast<long>(apStart.espError),
                    static_cast<unsigned long>(apStart.before.internalFree),
                    static_cast<unsigned long>(apStart.before.internalLargest),
                    static_cast<unsigned long>(apStart.after.internalFree),
                    static_cast<unsigned long>(apStart.after.internalLargest),
                    static_cast<unsigned long>(apStart.before.dmaFree),
                    static_cast<unsigned long>(apStart.before.dmaLargest),
                    static_cast<unsigned long>(apStart.after.dmaFree),
                    static_cast<unsigned long>(apStart.after.dmaLargest));
      // A failed Wi-Fi initialization can retain driver allocations for the
      // rest of this boot. An immediate retry can have less headroom and may
      // reach the driver's unsafe AP-start path.
      const std::string failureMessage =
          std::string(message) +
          " Restart the device before retrying; if it repeats, share device status.";
      lockState();
      rememberError(networkStartCode(apStart.failedStep), failureMessage);
      unlockState();
      (void)networkOwner->stopWiFi();
      return false;
    }
    lockState();
    startedAp_ = true;
    hotspotFallback_ = !fallbackReason.empty();
    hotspotFallbackReason_ = fallbackReason;
    networkTransport_ = "hotspot";
    networkSsid_ = apSsid;
    unlockState();
    Serial.printf(
        "DEVICE_TRANSFER_HTTP: started AP fallback=%d reason=%s\n",
        !fallbackReason.empty(), fallbackReason.c_str());
  }

  if (mode == "firmware" && firmware_maintenance::active()) {
    observeResources("before_listener_admission");
    const firmware_maintenance::policy::ResourceAdmission admission =
        firmware_maintenance::policy::admit(
            firmware_maintenance::policy::ResourcePhase::BeforeListener,
            resourceSnapshot());
    if (admission !=
        firmware_maintenance::policy::ResourceAdmission::Admitted) {
      firmware_maintenance::setStage(firmware_maintenance::Stage::Failed);
      setLastError(
          firmware_maintenance::policy::resourceAdmissionCode(admission),
          "maintenance resource admission failed before HTTPS listener");
      return false;
    }
  }

  observeResources("before_listener");
  errno = 0;
  server_.begin();
  const int listenerError = errno;
  listenerReady_ = static_cast<bool>(server_);
  observeNetwork("listener_begin", true);
  observeTransport("listener_begin", listenerReady_ ? 0 : listenerError);
  if (!listenerReady_) {
    setLastError("http_listener_start", "transfer HTTPS listener failed to bind/listen");
    return false;
  }
  server_.setNoDelay(true);
  Serial.printf(
      "DEVICE_TRANSFER_HTTP: listener started port=%u transport=%s "
      "free_heap=%u\n",
      static_cast<unsigned>(port_), lanReady ? "lan" : "hotspot",
      static_cast<unsigned>(ESP.getFreeHeap()));
  observeResources("network_ready");
  if (firmware_maintenance::active())
    firmware_maintenance::setStage(firmware_maintenance::Stage::Ready);
  lockState();
  sessionListening_ = true;
  unlockState();
  signalStatusChanged();
  return true;
}

void HttpTransferServer::stopNetwork() {
  lockState();
  const bool startedAp = startedAp_;
  const bool startedStation = startedStation_;
  const bool hadNetworkActivity = !networkTransport_.empty();
  NetworkOperationOwner *networkOwner = networkOperationOwner_;
  startedAp_ = false;
  startedStation_ = false;
  hotspotFallback_ = false;
  hotspotFallbackReason_.clear();
  networkTransport_.clear();
  networkSsid_.clear();
  apPassphrase_.clear();
  unlockState();

  server_.stop();
  listenerReady_ = false;
  if (networkOwner == nullptr)
    return;
  bool stopped = true;
  if (startedAp)
    stopped = networkOwner->stopAccessPoint(true) && stopped;
  if (startedStation)
    stopped = networkOwner->disconnectStation(true) && stopped;
  if (hadNetworkActivity)
    stopped = networkOwner->stopWiFi() && stopped;
  observeNetwork("network_stop_returned", true);
  observeTransport("network_stop_returned", stopped ? 0 : -1);
  if (!stopped) {
    lockState();
    networkStopFailed_ = true;
    unlockState();
  }
}

void HttpTransferServer::runWorker() {
  Serial.printf(
      "DEVICE_TRANSFER_HTTP: worker started core=%d free_heap=%u stack_words=%u\n",
      xPortGetCoreID(), static_cast<unsigned>(ESP.getFreeHeap()),
      static_cast<unsigned>(uxTaskGetStackHighWaterMark(nullptr)));
  if (!startNetwork()) {
    lockState();
    const bool startupFailed = enabled_;
    armWorkerRetirementLocked();
    enabled_ = false;
    mode_.clear();
    apPassphrase_.clear();
    sessionToken_.clear();
    transferGeneration_ = nextHttpTransferGeneration(transferGeneration_);
    if (startupFailed && lastErrorCode_.empty()) {
      rememberError("wifi_unavailable",
                    "could not start LAN or device hotspot");
    }
    unlockState();
    stopNetwork();
    observeResources("network_stopped");
    if (networkOperationOwner_ != nullptr && !networkOperationOwner_->release()) {
      lockState();
      networkStopFailed_ = true;
      if (lastErrorCode_.empty())
        rememberError("operation_owner_poisoned",
                      "internal transfer owner could not be safely released");
      unlockState();
    }
    observeResources("owner_released");
    lockState();
    const bool releasePowerLock = powerLockHeld_;
    powerLockHeld_ = false;
    unlockState();
    if (releasePowerLock)
      power_management::release(power_management::LockDomain::Transfer);
    if (firmware_maintenance::active())
      firmware_maintenance::setStage(firmware_maintenance::Stage::Failed);
    signalStatusChanged();
    return;
  }
  uint32_t lastHealthLogMs = 0;
  while (true) {
    lockState();
    const bool enabled = enabled_;
    unlockState();
    if (!enabled) {
      lockState();
      if (enabled_) {
        unlockState();
        continue;
      }
      unlockState();
      for (size_t index = 0; index < handlerCount_; ++index)
        handlers_[index].handler->workerWillStop();
      stopNetwork();
      observeResources("network_stopped");
      if (networkOperationOwner_ != nullptr && !networkOperationOwner_->release()) {
        lockState();
        networkStopFailed_ = true;
        if (lastErrorCode_.empty())
          rememberError("operation_owner_poisoned",
                        "internal transfer owner could not be safely released");
        unlockState();
      }
      observeResources("owner_released");
      lockState();
      const bool releasePowerLock = powerLockHeld_;
      powerLockHeld_ = false;
      unlockState();
      if (releasePowerLock) {
        power_management::release(power_management::LockDomain::Transfer);
      }
      return;
    }
    observeNetwork("network_observed");
    WiFiClient acceptedClient = server_.accept();
    if (acceptedClient) {
      ++acceptedClients_;
      if (acceptedClients_ == 1) observeTransport("first_tcp_accepted");
      observeResources("client_accepted");
      const HttpTransferStatus networkStatus = status();
      Serial.printf(
          "DEVICE_TRANSFER_HTTP: accepted client transport=%s stations=%u "
          "free_heap=%u stack_words=%u\n",
          networkStatus.networkTransport.c_str(),
          static_cast<unsigned>(networkStatus.networkTransport == "hotspot"
                                    ? networkOperationOwner_->accessPointClientCount()
                                    : 0),
          static_cast<unsigned>(ESP.getFreeHeap()),
          static_cast<unsigned>(uxTaskGetStackHighWaterMark(nullptr)));
      TransferClient client;
      lockTlsIdentity();
      const TransferTlsIdentity tlsIdentity = tlsIdentityStore_.active();
      unlockTlsIdentity();
      if (!client.begin(acceptedClient, tlsIdentity)) {
        const TransferTlsHandshakeDiagnostics &diagnostics =
            client.handshakeDiagnostics();
        char message[512] = {};
        std::snprintf(
            message, sizeof(message),
            "stage=%s result=%ld lastEsp=0x%08lx tls=0x%08lx "
            "flags=0x%08lx internalBefore=%lu internalLargestBefore=%lu "
            "internalAfter=%lu internalLargestAfter=%lu dmaBefore=%lu "
            "dmaLargestBefore=%lu dmaAfter=%lu dmaLargestAfter=%lu "
            "psramBefore=%lu psramLargestBefore=%lu psramAfter=%lu "
            "psramLargestAfter=%lu",
            transferTlsFailureStageName(diagnostics.stage),
            static_cast<long>(diagnostics.sessionResult),
            static_cast<unsigned long>(
                static_cast<uint32_t>(diagnostics.lastEspError)),
            static_cast<unsigned long>(
                static_cast<uint32_t>(diagnostics.tlsErrorCode)),
            static_cast<unsigned long>(
                static_cast<uint32_t>(diagnostics.tlsFlags)),
            static_cast<unsigned long>(diagnostics.before.internalFree),
            static_cast<unsigned long>(diagnostics.before.internalLargest),
            static_cast<unsigned long>(diagnostics.after.internalFree),
            static_cast<unsigned long>(diagnostics.after.internalLargest),
            static_cast<unsigned long>(diagnostics.before.dmaFree),
            static_cast<unsigned long>(diagnostics.before.dmaLargest),
            static_cast<unsigned long>(diagnostics.after.dmaFree),
            static_cast<unsigned long>(diagnostics.after.dmaLargest),
            static_cast<unsigned long>(diagnostics.before.psramFree),
            static_cast<unsigned long>(diagnostics.before.psramLargest),
            static_cast<unsigned long>(diagnostics.after.psramFree),
            static_cast<unsigned long>(diagnostics.after.psramLargest));
        ++tlsFailed_;
        if (tlsFailed_ <= 3) observeTransport(transferTlsFailureStageName(diagnostics.stage), diagnostics.lastEspError);
        setLastError(transferTlsFailureCode(diagnostics), message);
        Serial.printf(
            "DEVICE_TRANSFER_HTTP: rejected client before secure request %s\n",
            message);
        vTaskDelay(pdMS_TO_TICKS(2));
        observeResources("tls_failed");
        continue;
      }
      ++tlsSucceeded_;
      if (tlsSucceeded_ == 1) observeTransport("first_tls_ready");
      observeResources("tls_ready");
      lockState();
      activeClient_ = &client;
      unlockState();
      for (size_t requestIndex = 0;
           requestIndex < HTTP_MAX_REQUESTS_PER_TLS_CONNECTION;
           ++requestIndex) {
        client.resetHttpResponsePolicy(
            requestIndex + 1 < HTTP_MAX_REQUESTS_PER_TLS_CONNECTION);
        lockState();
        const bool stillEnabled = enabled_;
        requestInProgress_ = stillEnabled;
        currentRequestAuthorized_ = false;
        currentAuthorizationBits_ = 0;
        unlockState();
        if (!stillEnabled || !handleClient(client, requestIndex))
          break;
        lockState();
        if (currentRequestAuthorized_)
          lastUsefulTrafficMs_ = millis();
        requestInProgress_ = false;
        currentRequestAuthorized_ = false;
        unlockState();
        ui_scheduler::notify(ui_scheduler::WakeReason::Transfer);
      }
      lockState();
      activeClient_ = nullptr;
      if (currentRequestAuthorized_)
        lastUsefulTrafficMs_ = millis();
      requestInProgress_ = false;
      currentRequestAuthorized_ = false;
      unlockState();
      client.stop();
      observeResources("client_closed");
      ui_scheduler::notify(ui_scheduler::WakeReason::Transfer);
    } else {
      const uint32_t now = millis();
      if (now - lastHealthLogMs >= 1000) {
        lastHealthLogMs = now;
        const HttpTransferStatus networkStatus = status();
        Serial.printf(
            "DEVICE_TRANSFER_HTTP: waiting transport=%s clients=%u url=%s "
            "free_heap=%u stack_words=%u\n",
            networkStatus.networkTransport.c_str(),
            static_cast<unsigned>(networkStatus.networkTransport == "hotspot"
                                      ? networkOperationOwner_->accessPointClientCount()
                                      : 0),
            networkStatus.baseUrl.c_str(),
            static_cast<unsigned>(ESP.getFreeHeap()),
            static_cast<unsigned>(uxTaskGetStackHighWaterMark(nullptr)));
      }
      vTaskDelay(pdMS_TO_TICKS(2));
    }
  }
}

void HttpTransferServer::workerTaskThunk(void *arg) {
  auto *server = static_cast<HttpTransferServer *>(arg);
  if (server != nullptr) {
    server->runWorker();
    server->lockState();
    server->workerStopped_ = true;
    server->unlockState(false);
  }
  // No callouts or owned resources remain after publishing the stopped bit.
  // Keep the handle alive until process() has actually reclaimed its storage.
  for (;;)
    vTaskSuspend(nullptr);
}

HttpTransferStatus HttpTransferServer::status() const {
  lockState();
  device_transfer::SnapshotLock stateLock([this] { unlockState(); });
  const bool configured = configured_;
  const bool enabled = enabled_;
  const bool startedAp = startedAp_;
  const bool startedStation = startedStation_;
  const uint16_t port = port_;
  const std::string mode = mode_;
  const std::string apSsid = apSsid_;
  const std::string apPassphrase = apPassphrase_;
  const std::string networkTransport = networkTransport_;
  const std::string networkSsid = networkSsid_;
  const bool hotspotFallback = hotspotFallback_;
  const std::string hotspotFallbackReason = hotspotFallbackReason_;
  const std::string sessionToken = sessionToken_;
  const uint32_t transferGeneration = transferGeneration_;
  const std::string lastErrorCode = lastErrorCode_;
  const std::string lastErrorMessage = lastErrorMessage_;
  const uint32_t errorSequence = errorSequence_;
  const TransferFailureRecord lastTransferFailure = lastTransferFailure_;
  const uint32_t lastUsefulTrafficMs = lastUsefulTrafficMs_;
  const uint32_t statusRevision = statusRevision_;
  const uint32_t minimumInternalFree = minimumInternalFree_;
  const uint32_t minimumInternalLargest = minimumInternalLargest_;
  const uint32_t minimumDmaFree = minimumDmaFree_;
  const uint32_t minimumDmaLargest = minimumDmaLargest_;
  const uint32_t minimumPsramFree = minimumPsramFree_;
  const uint32_t minimumPsramLargest = minimumPsramLargest_;
  const uint32_t workerStackHighWaterBytes = workerStackHighWaterBytes_;
  NetworkOperationOwner *networkOwner = networkOperationOwner_;
  const std::string resourcePhase = resourcePhase_;
  const NetworkStartResult networkStart = networkStart_;
  // Only authenticated work may extend the transfer lifetime. A client that
  // stalls before authorization must not keep the AP awake indefinitely.
  const bool authorizedRequestInProgress =
      requestInProgress_ && currentRequestAuthorized_;
  stateLock.release();
  lockTlsIdentity();
  device_transfer::SnapshotLock tlsLock([this] { unlockTlsIdentity(); });
  const std::string tlsCertificateSha256 =
      tlsIdentityStore_.active().certificateSha256;
  const uint32_t tlsIdentityVersion = tlsIdentityStore_.active().version;
  const std::string pendingTlsCertificateSha256 =
      tlsIdentityStore_.pending().certificateSha256;
  const uint32_t pendingTlsIdentityVersion =
      tlsIdentityStore_.pending().version;
  tlsLock.release();

  std::string baseUrl;
  if (enabled) {
    IPAddress ip =
        networkOwner == nullptr ? IPAddress()
        : startedAp ? IPAddress(networkOwner->accessPointIPAddress())
                    : (startedStation ? IPAddress(networkOwner->stationIPAddress()) : IPAddress());
    if (ip != IPAddress()) {
      baseUrl = std::string("https://") + ip.toString().c_str() + ":" +
                std::to_string(port);
    }
  }
  HttpTransferStatus result;
  result.configured = configured;
  result.enabled = enabled;
  result.port = port;
  result.mode = mode;
  result.baseUrl = std::move(baseUrl);
  result.apSsid = startedAp ? apSsid : "";
  result.apPassphrase = startedAp ? apPassphrase : "";
  result.networkTransport = networkTransport;
  result.networkSsid = networkSsid;
  result.hotspotFallback = hotspotFallback;
  result.hotspotFallbackReason = hotspotFallbackReason;
  result.sessionToken = sessionToken;
  result.tlsCertificateSha256 = tlsCertificateSha256;
  result.tlsIdentityVersion = tlsIdentityVersion;
  result.pendingTlsCertificateSha256 = pendingTlsCertificateSha256;
  result.pendingTlsIdentityVersion = pendingTlsIdentityVersion;
  result.transferGeneration = transferGeneration;
  result.statusRevision = statusRevision;
  result.secureTransferV1 =
      tlsIdentityVersion != 0 &&
      validTlsCertificateSha256(tlsCertificateSha256);
  result.signedMapStreamV1 = true;
  result.legacyArchivePolicy = "disabled";
  result.lastErrorCode = lastErrorCode;
  result.lastErrorMessage = lastErrorMessage;
  result.errorSequence = errorSequence;
  result.lastTransferFailure = lastTransferFailure;
  result.lastUsefulTrafficMs = lastUsefulTrafficMs;
  result.authorizedRequestInProgress = authorizedRequestInProgress;
  result.internalFree = heap_caps_get_free_size(MALLOC_CAP_INTERNAL | MALLOC_CAP_8BIT);
  result.internalLargest =
      heap_caps_get_largest_free_block(MALLOC_CAP_INTERNAL | MALLOC_CAP_8BIT);
  result.dmaFree = heap_caps_get_free_size(MALLOC_CAP_DMA | MALLOC_CAP_8BIT);
  result.dmaLargest =
      heap_caps_get_largest_free_block(MALLOC_CAP_DMA | MALLOC_CAP_8BIT);
  result.psramFree =
      heap_caps_get_free_size(MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT);
  result.psramLargest =
      heap_caps_get_largest_free_block(MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT);
  result.minimumInternalFree =
      minimumInternalFree == UINT32_MAX ? result.internalFree : minimumInternalFree;
  result.minimumInternalLargest = minimumInternalLargest == UINT32_MAX
                                      ? result.internalLargest
                                      : minimumInternalLargest;
  result.minimumDmaFree =
      minimumDmaFree == UINT32_MAX ? result.dmaFree : minimumDmaFree;
  result.minimumDmaLargest = minimumDmaLargest == UINT32_MAX
                                 ? result.dmaLargest
                                 : minimumDmaLargest;
  result.minimumPsramFree = minimumPsramFree == UINT32_MAX
                                ? result.psramFree
                                : minimumPsramFree;
  result.minimumPsramLargest = minimumPsramLargest == UINT32_MAX
                                   ? result.psramLargest
                                   : minimumPsramLargest;
  result.workerStackHighWaterBytes = workerStackHighWaterBytes;
  result.internalOwnerStackHighWaterBytes =
      networkOwner == nullptr ? 0 : networkOwner->stackHighWaterBytes();
  result.resourcePhase = resourcePhase;
  result.networkStart = networkStart;
  return result;
}

bool HttpTransferServer::isRequestAuthorized(
    const HttpRequest &request) {
  lockState();
  const bool enabled = enabled_;
  const std::string sessionToken = sessionToken_;
  const uint32_t transferGeneration = transferGeneration_;
  const uint64_t authenticatedBleSessionId = authenticatedBleSessionId_;
  const bool generationMatches = isHttpTransferGenerationCurrent(
      enabled, transferGeneration, request.transferGeneration);
  const bool tokenPresent = !sessionToken.empty();
  const bool bleBound = authenticatedBleSessionId != 0;
  const bool tokenMatches = generationMatches && bleBound && tokenPresent &&
      constantTimeEqual(request.transferToken, sessionToken);
  const bool authorized =
      generationMatches && bleBound && tokenPresent && tokenMatches;
  currentAuthorizationBits_ = failure_policy::authorizationBits(
      enabled, tokenPresent, tokenMatches, generationMatches, bleBound, false);
  currentRequestAuthorized_ = authorized;
  if (authorized) {
    lastUsefulTrafficMs_ = millis();
  }
  unlockState();
  return authorized;
}

void HttpTransferServer::noteDiagnosticsModeDecision(bool matches) {
  lockState();
  currentAuthorizationBits_ =
      (currentAuthorizationBits_ & ~uint8_t{32}) | (matches ? 32U : 0U);
  unlockState();
}

bool HttpTransferServer::bindResourceOperation(
    const HttpRequest &request, const std::string &mode,
    const std::string &operationID) {
  lockState();
  const bool authorized =
      isHttpTransferGenerationCurrent(enabled_, transferGeneration_,
                                      request.transferGeneration) &&
      mode_ == mode && authenticatedBleSessionId_ != 0 &&
      !sessionToken_.empty() && constantTimeEqual(request.transferToken, sessionToken_);
  const bool bound = authorized && lifecycle_resources::bindOperation(
      resourceOperation_, operationID.c_str());
  unlockState();
  if (bound)
    observeResources("operation_selected");
  return bound;
}

HttpTransferServer::CommitGrant HttpTransferServer::beginAuthorizedCommit(
    const HttpRequest &request, const std::string &mode,
    const std::string &operation, const std::string &artifact) {
  lockState();
  const bool authorized =
      isHttpTransferGenerationCurrent(enabled_, transferGeneration_,
                                      request.transferGeneration) &&
      authenticatedBleSessionId_ != 0 && !sessionToken_.empty() &&
      constantTimeEqual(request.transferToken, sessionToken_);
  CommitGrant grant = 0;
  try {
    grant = commitBoundary_.begin(authorized, mode_ == mode,
        (request.method == "PUT" || request.method == "POST") &&
            request.path == operation, operation, artifact);
  } catch (const std::bad_alloc &) {
    // No grant was published; do not leave the state mutex locked.
  }
  if (grant != 0) {
    // A generic OTA request has no map identity header. Keep its adapter-bound
    // operation, while accepting only validated UUID syntax for map identity.
    if (mode == "map")
      (void)lifecycle_resources::bindOperation(resourceOperation_, request.mapOperationID.c_str());
    currentRequestAuthorized_ = true;
    lastUsefulTrafficMs_ = millis();
  }
  unlockState();
  if (grant != 0)
    observeResources("commit_granted");
  return grant;
}

bool HttpTransferServer::endAuthorizedCommit(CommitGrant grant) {
  lockState();
  const bool ended = commitBoundary_.end(grant);
  unlockState();
  if (ended) {
    observeResources("grant_released");
    signalStatusChanged();
  }
  return ended;
}

void HttpTransferServer::setCommitAdmissionClosed(bool closed) {
  lockState();
  commitBoundary_.closeAdmission(closed);
  unlockState();
}

bool HttpTransferServer::commitInProgress() const {
  lockState();
  const bool active = commitBoundary_.active();
  unlockState();
  return active;
}

void HttpTransferServer::beginShutdown() {
  setCommitAdmissionClosed(true);
  observeResources("shutdown_requested");
  clearAuthenticatedBleSession();
}

void HttpTransferServer::pollShutdown() {
  lockState();
  const bool stop = commitBoundary_.admissionClosed() && !commitBoundary_.active();
  unlockState();
  if (stop)
    clearAuthenticatedBleSession();
  process();
}

bool HttpTransferServer::isShutdownQuiescent() const {
  lockState();
  const bool quiet = commitBoundary_.admissionClosed() && !commitBoundary_.active() &&
      !enabled_ && workerTask_ == nullptr && !startedAp_ && !startedStation_ &&
      !networkStopFailed_;
  unlockState();
  return quiet;
}

bool HttpTransferServer::pollWorkerStopped() {
  process();
  lockState();
  const bool stopped = workerTask_ == nullptr;
  unlockState();
  return stopped;
}

bool HttpTransferServer::handleClient(TransferClient &client,
                                      size_t requestIndex) {
  const uint32_t requestStartedMs = millis();
  HttpHeaderBudget headerBudget;
  std::string requestLine;
  const ReadLineResult requestLineResult =
      readLine(client, requestLine, headerBudget, requestStartedMs,
               httpRequestLineTimeoutMs(requestIndex));
  if (requestLineResult == ReadLineResult::Timeout) {
    // A reused connection or a WebKit preconnection may go idle without ever
    // sending another request. Close a zero-byte socket silently so a future
    // pinned client can take the single worker; partial first lines still
    // receive an explicit 408 and remain covered by the header deadline.
    if (headerBudget.totalBytes != 0)
      sendError(client, 408, "timeout", "request timed out");
    return false;
  }
  if (requestLineResult == ReadLineResult::TooLarge) {
    sendError(client, 431, "headers_too_large",
              "request headers exceed device limits");
    return false;
  }
  if (requestLineResult == ReadLineResult::Disconnected &&
      headerBudget.totalBytes == 0) {
    // URLSession and WKWebView may retire an otherwise reusable connection
    // without sending another request. This is an ordinary handoff, not a
    // malformed request and not a device-transfer error.
    return false;
  }
  if (requestLineResult != ReadLineResult::Complete) {
    sendError(client, 400, "bad_request", "request line is incomplete");
    return false;
  }

  HttpRequest request;
  if (!parseHttpRequestLine(requestLine, request.method, request.path)) {
    sendError(client, 400, "bad_request", "invalid request line");
    return false;
  }

  std::string line;
  HttpSecurityHeaders securityHeaders;
  while (true) {
    const ReadLineResult headerResult =
        readLine(client, line, headerBudget, requestStartedMs);
    if (headerResult == ReadLineResult::Timeout) {
      sendError(client, 408, "timeout", "request headers timed out");
      return false;
    }
    if (headerResult == ReadLineResult::TooLarge) {
      sendError(client, 431, "headers_too_large",
                "request headers exceed device limits");
      return false;
    }
    if (headerResult != ReadLineResult::Complete) {
      sendError(client, 400, "bad_request", "request headers are incomplete");
      return false;
    }
    if (line.empty())
      break;
    const size_t colon = line.find(':');
    if (colon == std::string::npos || colon == 0) {
      sendError(client, 400, "bad_header", "request header is invalid");
      return false;
    }
    const std::string rawName = line.substr(0, colon);
    std::string name = lower(rawName);
    std::string value = trim(line.substr(colon + 1));
    if (rawName != trim(rawName) || !validHttpHeaderName(name)) {
      sendError(client, 400, "bad_header", "request header name is invalid");
      return false;
    }
    securityHeaders.accept(name, name == "content-type" ? lower(value) : value);
  }
  if (securityHeaders.hasAmbiguousFraming()) {
    sendError(client, 400, "ambiguous_framing",
              "transfer encoding is not supported");
    return false;
  }
  request.mapContentSession = std::move(securityHeaders.mapContentSession);
  request.mapLogicalID = std::move(securityHeaders.mapLogicalID);
  request.mapManifestReceipt = std::move(securityHeaders.mapManifestReceipt);
  request.mapSignedManifestReceipt = std::move(securityHeaders.mapSignedManifestReceipt);
  request.mapStreamBytes = std::move(securityHeaders.mapStreamBytes);
  request.mapOperationAdmissionEpoch = std::move(securityHeaders.mapOperationAdmissionEpoch);
  request.mapOperationAdmissionRevision = securityHeaders.mapOperationAdmissionRevision;
  request.hasMapOperationAdmissionRevision = securityHeaders.hasMapOperationAdmissionRevision;
  request.mapOperationID = std::move(securityHeaders.mapOperationID);
  request.mapStreamSHA256 = std::move(securityHeaders.mapStreamSHA256);
  request.mapOperationHeadersPresent = securityHeaders.mapOperationSeen || securityHeaders.mapStreamSHA256Seen || securityHeaders.mapOperationAdmissionRevisionSeen || securityHeaders.mapOperationAdmissionEpochSeen || securityHeaders.operationIdentityHeadersSeen != 0;
  request.transferToken = std::move(securityHeaders.transferToken);
  request.contentType = std::move(securityHeaders.contentType);
  request.contentLength = securityHeaders.contentLength;
  request.hasContentLength = securityHeaders.hasContentLength;
  request.connectionClose = securityHeaders.connectionClose;
  request.connectionReuseRequested =
      securityHeaders.connectionReuseRequested;
  // Parsing storage is not needed by the endpoint handler. Release it before
  // renderer metrics take their heap sample or build a response so a short
  // request line/header cannot overlap those bounded allocations.
  std::string().swap(requestLine);
  std::string().swap(line);
  client.setHttpRequestBodyLength(request.hasContentLength
                                      ? request.contentLength
                                      : 0);
  lockState();
  request.transferGeneration = transferGeneration_;
  if (requestSequence_ == UINT64_MAX) {
    unlockState();
    sendError(client, 503, "request_sequence_exhausted", "device restart required");
    return false;
  }
  request.requestSequence = ++requestSequence_;
  unlockState();

  HttpRequestHandler *handler = handlerForPath(request.path);
  const bool handled =
      handler != nullptr && handler->handleRequest(request, client);
  // A handler Boolean identifies route ownership, while the stream records
  // whether its response actually reached the declared boundary. Never append
  // a second status after a partial response and never reuse that TLS stream.
  if (client.httpResponseWriteFailed() ||
      (client.httpResponseWriteStarted() && !handled) ||
      (handler != nullptr && !client.connected())) {
    client.noteFailure(TransferFailureReason::HandlerAbort);
    TransferFailureRecord failure = client.failureRecord();
    lockState();
    failure.generation = request.transferGeneration;
    failure.authorizationBits = currentAuthorizationBits_;
    if (lastTransferFailure_.reason == TransferFailureReason::None)
      lastTransferFailure_ = failure;
    unlockState();
    client.requestHttpResponseClose();
    client.stop();
    if (handler != nullptr)
      handler->responseDidAbort(request);
    return false;
  }
  if (handled) {
    lockState();
    const bool authorized = currentRequestAuthorized_;
    unlockState();
    // An unauthenticated client must not occupy the single transfer worker for
    // the graceful-close deadline. Authenticated requests receive the durable
    // response boundary needed before a handler may change transfer state.
    const bool shortUnauthenticatedCompletion =
        !authorized &&
        handler->allowShortUnauthenticatedResponseCompletion(request);
    lockState();
    const bool generationStillCurrent =
        isHttpTransferGenerationCurrent(enabled_, transferGeneration_,
                                        request.transferGeneration) &&
        authenticatedBleSessionId_ != 0;
    unlockState();
    const bool keepAlive = shouldReuseAuthenticatedHttpConnection(
        authorized, generationStillCurrent, request.connectionClose,
        client.httpResponseKeepAlive(), client.connected());
    if (keepAlive)
      return true;
    const bool peerClosedCleanly =
        (authorized || shortUnauthenticatedCompletion) &&
        finishHttpResponse(client, authorized ? kHttpResponseCloseTimeoutMs
                                              : 250U);
    client.stop();
    handler->responseDidComplete(request, peerClosedCleanly);
    return false;
  }

  client.requestHttpResponseClose();
  sendError(client, 404, "not_found", "device transfer endpoint not found");
  return false;
}

HttpRequestHandler *
HttpTransferServer::handlerForPath(const std::string &path) const {
  HttpRequestHandler *best = nullptr;
  size_t bestLength = 0;
  for (size_t i = 0; i < handlerCount_; ++i) {
    const HandlerRegistration &registration = handlers_[i];
    if (registration.handler == nullptr)
      continue;
    const std::string &prefix = registration.pathPrefix;
    if (path.compare(0, prefix.size(), prefix) == 0 &&
        prefix.size() >= bestLength) {
      best = registration.handler;
      bestLength = prefix.size();
    }
  }
  return best;
}

std::string HttpTransferServer::generateSessionToken() const {
  static constexpr char kHex[] = "0123456789abcdef";
  std::string token;
  token.reserve(32);
  for (int i = 0; i < 4; ++i) {
    uint32_t value = esp_random();
    for (int shift = 28; shift >= 0; shift -= 4) {
      token.push_back(kHex[(value >> shift) & 0x0F]);
    }
  }
  return token;
}

void HttpTransferServer::sendError(TransferClient &client, int status,
                                   const std::string &code,
                                   const std::string &message) {
  setLastError(code, message);
  sendHttpError(client, status, code, message);
}

void HttpTransferServer::rememberError(const std::string &code,
                                       const std::string &message) {
  lastErrorCode_ = code;
  lastErrorMessage_ = message;
  errorSequence_ = nextHttpTransferGeneration(errorSequence_);
}

void HttpTransferServer::observeResources(const char *phase) {
  const uint32_t internalFree =
      heap_caps_get_free_size(MALLOC_CAP_INTERNAL | MALLOC_CAP_8BIT);
  const uint32_t internalLargest =
      heap_caps_get_largest_free_block(MALLOC_CAP_INTERNAL | MALLOC_CAP_8BIT);
  const uint32_t dmaFree =
      heap_caps_get_free_size(MALLOC_CAP_DMA | MALLOC_CAP_8BIT);
  const uint32_t dmaLargest =
      heap_caps_get_largest_free_block(MALLOC_CAP_DMA | MALLOC_CAP_8BIT);
  const uint32_t psramFree =
      heap_caps_get_free_size(MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT);
  const uint32_t psramLargest =
      heap_caps_get_largest_free_block(MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT);
  const TaskHandle_t currentTask = xTaskGetCurrentTaskHandle();
  lockState();
  minimumInternalFree_ = std::min(minimumInternalFree_, internalFree);
  minimumInternalLargest_ = std::min(minimumInternalLargest_, internalLargest);
  minimumDmaFree_ = std::min(minimumDmaFree_, dmaFree);
  minimumDmaLargest_ = std::min(minimumDmaLargest_, dmaLargest);
  minimumPsramFree_ = std::min(minimumPsramFree_, psramFree);
  minimumPsramLargest_ = std::min(minimumPsramLargest_, psramLargest);
  if (workerTask_ != nullptr && currentTask == workerTask_) {
    workerStackHighWaterBytes_ =
        static_cast<uint32_t>(uxTaskGetStackHighWaterMark(nullptr));
    workerStackSampleAvailable_ = true;
  }
  resourcePhase_ = phase == nullptr ? "unknown" : phase;
  lifecycle_resources::Snapshot sample;
  NetworkOperationOwner *owner = networkOperationOwner_;
  // At most 64 five-record checkpoints per admitted session. Repeated payload
  // samples and arbitrary handler phases cannot flood the reserved recorder.
  const bool emit = resourceCycle_ != 0 && resourceSample_ < 64 &&
                    lifecycle_resources::checkpoint(phase);
  if (emit) {
    sample.cycle = resourceCycle_;
    sample.sample = ++resourceSample_;
    sample.generation = transferGeneration_;
    sample.free[0] = internalFree; sample.largest[0] = internalLargest;
    sample.free[1] = dmaFree; sample.largest[1] = dmaLargest;
    sample.free[2] = psramFree; sample.largest[2] = psramLargest;
    sample.minimumFree[0] = minimumInternalFree_;
    sample.minimumFree[1] = minimumDmaFree_;
    sample.minimumFree[2] = minimumPsramFree_;
    sample.minimumLargest[0] = minimumInternalLargest_;
    sample.minimumLargest[1] = minimumDmaLargest_;
    sample.minimumLargest[2] = minimumPsramLargest_;
    sample.tlsStack = workerStackHighWaterBytes_;
    sample.stackAvailableMask = workerStackSampleAvailable_ ? 1U : 0U;
    sample.cleanupFailed = networkStopFailed_;
    std::memcpy(sample.mode, resourceMode_, sizeof(sample.mode));
    std::memcpy(sample.operation, resourceOperation_, sizeof(sample.operation));
  }
  unlockState();
  if (emit) {
    sample.ownerStack = owner == nullptr ? 0 : owner->stackHighWaterBytes();
    sample.rendererStack = renderer_diagnostics::rendererStackHighWaterBytes();
    if (owner != nullptr && owner->stackSampleAvailable())
      sample.stackAvailableMask |= 2U;
    if (renderer_diagnostics::rendererStackSampleAvailable())
      sample.stackAvailableMask |= 4U;
    char fields[320] = {};
    if (lifecycle_resources::metadata(fields, sample, phase))
      (void)ride_diagnostics::record(ride_diagnostics::Level::Info,
          "lifecycle", "transfer_checkpoint", fields);
    for (unsigned pool = 0; pool < 3; ++pool)
      if (lifecycle_resources::pool(fields, sample, pool))
        (void)ride_diagnostics::record(ride_diagnostics::Level::Info,
            "lifecycle", "transfer_resources", fields);
    if (lifecycle_resources::stacks(fields, sample))
      (void)ride_diagnostics::record(ride_diagnostics::Level::Info,
          "lifecycle", "transfer_stacks", fields);
  }
}

void HttpTransferServer::observeNetwork(const char *phase, bool force) {
  const uint32_t now = millis();
  if (!force && now - lastReadinessPollMs_ < 100) return;
  lastReadinessPollMs_ = now;
  lockState();
  NetworkOperationOwner *owner = networkOperationOwner_;
  const uint32_t generation = resourceCycle_;
  unlockState();
  if (owner == nullptr || generation == 0) return;
  const NetworkReadinessSnapshot sample = owner->networkReadiness();
  const auto &old = lastReadiness_;
  const bool changed = !readinessObserved_ ||
      sample.eventSequence != old.eventSequence ||
      sample.radioStarted != old.radioStarted || sample.station != old.station ||
      sample.apEventStarted != old.apEventStarted || sample.netifUp != old.netifUp ||
      sample.hasIP != old.hasIP || sample.dhcpStatus != old.dhcpStatus ||
      sample.dhcpError != old.dhcpError || sample.clients != old.clients ||
      sample.disconnectReason != old.disconnectReason;
  // Reserve the final snapshot even if the network churned through its budget.
  if ((!force && !changed) || (readinessSamples_ >= 15 &&
      std::strcmp(phase, "network_stop_returned") != 0)) return;
  ++readinessSamples_;
  lastReadiness_ = sample;
  readinessObserved_ = true;
  char fields[384] = {};
  int bytes = std::snprintf(fields, sizeof(fields),
      "{\"generation\":%lu,\"connectionGeneration\":%lu,\"phase\":\"%s\",\"available\":%s,"
      "\"radioStarted\":%s,\"stationMode\":%s,\"apEventStarted\":%s,"
      "\"netifUp\":%s,\"hasIP\":%s,\"dhcpStatus\":%ld,\"errorCode\":%ld,\"listenerReady\":%s}",
      static_cast<unsigned long>(generation), static_cast<unsigned long>(readinessGeneration_), phase, sample.available ? "true" : "false",
      sample.radioStarted ? "true" : "false", sample.station ? "true" : "false",
      sample.apEventStarted ? "true" : "false", sample.netifUp ? "true" : "false",
      sample.hasIP ? "true" : "false", static_cast<long>(sample.dhcpStatus),
      static_cast<long>(sample.dhcpError), listenerReady_ ? "true" : "false");
  if (bytes > 0 && static_cast<size_t>(bytes) < sizeof(fields))
    (void)ride_diagnostics::record(ride_diagnostics::Level::Info, "wifi", "readiness", fields);
  bytes = std::snprintf(fields, sizeof(fields),
      "{\"generation\":%lu,\"sequence\":%lu,\"eventUptimeMs\":%lu,"
      "\"apStarts\":%lu,\"apStops\":%lu,\"clientJoins\":%lu,\"clientLeaves\":%lu,"
      "\"dhcpLeases\":%lu,\"clients\":%u,\"disconnectReason\":%ld}",
      static_cast<unsigned long>(generation), static_cast<unsigned long>(sample.eventSequence),
      static_cast<unsigned long>(sample.eventUptimeMs), static_cast<unsigned long>(sample.apStarts),
      static_cast<unsigned long>(sample.apStops), static_cast<unsigned long>(sample.clientJoins),
      static_cast<unsigned long>(sample.clientLeaves), static_cast<unsigned long>(sample.dhcpLeases),
      static_cast<unsigned>(sample.clients), static_cast<long>(sample.disconnectReason));
  if (bytes > 0 && static_cast<size_t>(bytes) < sizeof(fields))
    (void)ride_diagnostics::record(ride_diagnostics::Level::Info, "wifi", "events", fields);
}

void HttpTransferServer::observeTransport(const char *phase, int32_t error) {
  lockState();
  const uint32_t generation = resourceCycle_;
  unlockState();
  char fields[240] = {};
  const int bytes = std::snprintf(fields, sizeof(fields),
      "{\"generation\":%lu,\"phase\":\"%s\",\"listenerReady\":%s,"
      "\"acceptedClients\":%lu,\"tlsSucceeded\":%lu,\"tlsFailed\":%lu,\"errorCode\":%ld}",
      static_cast<unsigned long>(generation), phase, listenerReady_ ? "true" : "false",
      static_cast<unsigned long>(acceptedClients_), static_cast<unsigned long>(tlsSucceeded_),
      static_cast<unsigned long>(tlsFailed_), static_cast<long>(error));
  if (bytes > 0 && static_cast<size_t>(bytes) < sizeof(fields))
    (void)ride_diagnostics::record(ride_diagnostics::Level::Info, "http", "transport", fields);
}

void HttpTransferServer::signalStatusChanged() {
  StatusChangedCallback callback = nullptr;
  lockState();
  statusRevision_ = nextHttpTransferGeneration(statusRevision_);
  callback = statusChangedCallback_;
  unlockState();
  if (callback != nullptr)
    callback();
}

// `transfer state_lock`: the server's state mutex waited for (`wait`: the
// task in `origin` waited while the task in `state` held it) or held
// (`held`: by the task in `state`) for 100 ms or more. `code` is the address
// of the call that took the lock, for addr2line against the build's ELF. The
// NimBLE host task takes this lock from the transfer-status write callback,
// so a long hold by the HTTP worker or the loop task delays the phone's write
// response. Both records are written by unlockState() after the give, so the
// recorder (a zero-wait producer take, never blocking) is never entered under
// this lock. Below the one-second warning level at most one record per phase
// and second is kept.
static constexpr uint32_t kStateLockReportMs = 100;
static constexpr uint32_t kStateLockWarningMs = 1000;
static std::atomic<uint32_t> stateLockLastReportMs[2]{};

static uintptr_t callSiteAddress(const void *returnAddress) {
  uintptr_t pc = reinterpret_cast<uintptr_t>(returnAddress);
#if defined(__XTENSA__)
  // Windowed-call return addresses carry the window increment in the top bits;
  // the call instruction itself sits three bytes before the return address.
  if ((pc & 0x80000000U) != 0)
    pc = (pc & 0x3fffffffU) | 0x40000000U;
  if (pc >= 3)
    pc -= 3;
#endif
  return pc;
}

static void recordStateLock(bool held, uint32_t durationMs,
                            const char *holderName, const void *site) {
  const uint32_t nowMs = millis();
  auto &limiter = stateLockLastReportMs[held ? 1 : 0];
  uint32_t previous = limiter.load(std::memory_order_relaxed);
  const uint32_t stamp = nowMs == 0 ? 1 : nowMs;
  if (durationMs < kStateLockWarningMs) {
    if ((previous && stamp - previous < 1000) ||
        !limiter.compare_exchange_strong(previous, stamp, std::memory_order_relaxed))
      return;
  } else {
    limiter.store(stamp, std::memory_order_relaxed);
  }
  const char *selfName = pcTaskGetName(nullptr);
  char fields[192] = {};
  const int written = std::snprintf(
      fields, sizeof(fields),
      "{\"phase\":\"%s\",\"durationMs\":%lu,\"state\":\"%s\","
      "\"origin\":\"%s\",\"code\":\"0x%08lx\"}",
      held ? "held" : "wait", static_cast<unsigned long>(durationMs),
      holderName[0] ? holderName : "none",
      selfName == nullptr ? "unknown" : selfName,
      static_cast<unsigned long>(callSiteAddress(site)));
  if (written > 0 && static_cast<size_t>(written) < sizeof(fields)) {
    (void)ride_diagnostics::record(durationMs >= kStateLockWarningMs
                                       ? ride_diagnostics::Level::Warning
                                       : ride_diagnostics::Level::Info,
                                   "transfer", "state_lock", fields);
  }
}

// Not inlined: the recorded call site is this function's return address.
__attribute__((noinline)) void HttpTransferServer::lockState() const {
  if (stateMutex_ == nullptr)
    return;
  uint32_t waitedMs = 0;
  StateOwner previous;
  if (xSemaphoreTake(stateMutex_, 0) != pdTRUE) {
    portENTER_CRITICAL(&stateProbeMux_);
    previous = stateOwner_;
    portEXIT_CRITICAL(&stateProbeMux_);
    const uint32_t startedMs = millis();
    xSemaphoreTake(stateMutex_, portMAX_DELAY);
    waitedMs = millis() - startedMs;
  }
  stateLockedMs_ = millis();
  stateLockWaitMs_ = waitedMs;
  stateWaitOwner_ = previous;
  StateOwner self;
  self.site = __builtin_return_address(0);
  if (const char *name = pcTaskGetName(nullptr))
    for (size_t i = 0; i + 1 < sizeof(self.name) && name[i]; ++i)
      self.name[i] = name[i];
  portENTER_CRITICAL(&stateProbeMux_);
  stateOwner_ = self;
  portEXIT_CRITICAL(&stateProbeMux_);
}

__attribute__((noinline)) void HttpTransferServer::unlockState(bool report) const {
  if (stateMutex_ == nullptr)
    return;
  const uint32_t heldMs = millis() - stateLockedMs_;
  const uint32_t waitedMs = stateLockWaitMs_;
  const StateOwner previous = stateWaitOwner_;
  portENTER_CRITICAL(&stateProbeMux_);
  const StateOwner self = stateOwner_;
  stateOwner_ = {};
  portEXIT_CRITICAL(&stateProbeMux_);
  xSemaphoreGive(stateMutex_);
  // The worker's final give publishes reclamation permission. Even logging
  // here could be interrupted by deletion while holding another lock.
  if (!report) return;
  if (waitedMs >= kStateLockReportMs)
    recordStateLock(false, waitedMs, previous.name, previous.site);
  if (heldMs >= kStateLockReportMs)
    recordStateLock(true, heldMs, self.name, self.site);
}

void HttpTransferServer::lockTlsIdentity() const {
  if (tlsIdentityMutex_ != nullptr)
    xSemaphoreTake(tlsIdentityMutex_, portMAX_DELAY);
}

void HttpTransferServer::unlockTlsIdentity() const {
  if (tlsIdentityMutex_ != nullptr)
    xSemaphoreGive(tlsIdentityMutex_);
}

void HttpTransferServer::interruptActiveClientLocked() const {
  // The server mutex protects object lifetime. The client's interrupt lease
  // separately fences every early close against descriptor reuse.
  if (activeClient_ != nullptr)
    activeClient_->interruptSocket();
}

bool sendHttpHead(TransferClient &client, int status, uint64_t contentLength,
                  const char *contentType,
                  const HttpResponseHeader *additionalHeaders,
                  size_t additionalHeaderCount) {
  std::string response = std::string("HTTP/1.1 ") + std::to_string(status) +
                         " " + httpReason(status) + "\r\n";
  if (contentType != nullptr && contentType[0] != '\0') {
    const std::string value(contentType);
    if (value.find('\r') != std::string::npos ||
        value.find('\n') != std::string::npos) {
      client.noteHttpResponseWriteFailed();
      return false;
    }
    response += "Content-Type: " + value + "\r\n";
  }
  for (size_t index = 0; index < additionalHeaderCount; ++index) {
    if (additionalHeaders == nullptr || additionalHeaders[index].name == nullptr ||
        additionalHeaders[index].value == nullptr) {
      client.noteHttpResponseWriteFailed();
      return false;
    }
    const std::string name(additionalHeaders[index].name);
    const std::string value(additionalHeaders[index].value);
    if (!validHttpHeaderName(name) || value.find('\r') != std::string::npos ||
        value.find('\n') != std::string::npos) {
      client.noteHttpResponseWriteFailed();
      return false;
    }
    response += name + ": " + value + "\r\n";
  }
  response += std::string("Connection: ") +
              client.httpResponseConnectionValue() +
              "\r\nContent-Length: " +
              std::to_string(contentLength) +
              "\r\nCache-Control: no-store\r\nPragma: no-cache\r\n\r\n";
  client.noteResponseHeaderStarted();
  const bool sent = writeHttpResponse(client, response);
  if (sent)
    client.noteResponseHeaderComplete();
  return sent;
}

bool writeHttpBytes(TransferClient &client, const uint8_t *data, size_t length,
                    uint32_t timeoutMs, size_t maximumChunkBytes,
                    uint32_t interChunkDelayMs) {
  client.noteHttpResponseWriteStarted();
  if ((data == nullptr && length != 0) || maximumChunkBytes == 0) {
    client.noteFailure(TransferFailureReason::InvalidWrite, length);
    client.noteHttpResponseWriteFailed();
    return false;
  }
  size_t offset = 0;
  uint32_t lastProgressMs = millis();
  while (offset < length &&
         !failure_policy::noProgressExpired(millis(), lastProgressMs,
                                            timeoutMs)) {
    if (!client.connected()) {
      client.noteFailure(TransferFailureReason::Disconnected, length, offset,
                         0, millis() - lastProgressMs);
      client.noteHttpResponseWriteFailed();
      return false;
    }
    const auto budget = response_write_policy::budget(
        length - offset, maximumChunkBytes, interChunkDelayMs,
        static_cast<uint32_t>(heap_caps_get_largest_free_block(
            MALLOC_CAP_DMA | MALLOC_CAP_8BIT)));
    if (budget.chunkBytes == 0) {
      client.noteHttpResponseNoProgressWait(budget.delayMs);
      vTaskDelay(pdMS_TO_TICKS(budget.delayMs));
      continue;
    }
    const size_t chunk = budget.chunkBytes;
    client.noteWriteAttempt(length, offset, chunk, millis() - lastProgressMs);
    const size_t written = client.write(data + offset, chunk);
    if (written == 0) {
      client.noteHttpResponseNoProgressWait(1);
      vTaskDelay(pdMS_TO_TICKS(1));
      continue;
    }
    offset += written;
    client.noteHttpResponseWriteProgress(written);
    lastProgressMs = millis();
    if (budget.delayMs != 0) {
      client.noteHttpResponseIntentionalDelay(budget.delayMs);
      vTaskDelay(pdMS_TO_TICKS(budget.delayMs));
    }
  }
  const bool complete = offset == length;
  if (!complete) {
    client.noteFailure(TransferFailureReason::NoProgressTimeout, length,
                       offset, 0, millis() - lastProgressMs);
    client.noteHttpResponseWriteFailed();
  }
  return complete;
}

bool sendHttpJson(TransferClient &client, int status, const std::string &body) {
  // Keep the bounded JSON allocation owned by the caller and stream it after
  // the small response head. Concatenating both into one std::string briefly
  // retained several growing internal-heap buffers before the final payload
  // crossed Arduino's external-allocation threshold.
  if (!sendHttpHead(client, status, body.size(), "application/json"))
    return false;
  return writeHttpBytes(client,
                        reinterpret_cast<const uint8_t *>(body.data()),
                        body.size());
}

bool sendHttpError(TransferClient &client, int status, const std::string &code,
                   const std::string &message) {
  return sendHttpJson(
      client, status,
      std::string("{\"ok\":false,\"error\":{\"code\":\"") + jsonEscape(code) +
          "\",\"message\":\"" + jsonEscape(message) + "\"}}");
}

bool readHttpBody(TransferClient &client, uint64_t contentLength,
                  uint64_t maxLength, std::string &body,
                  uint32_t timeoutMs) {
  body.clear();
  if (contentLength > maxLength)
    return false;
  body.reserve(static_cast<size_t>(contentLength));
  uint8_t buffer[256];
  uint64_t remaining = contentLength;
  uint32_t lastReadMs = millis();
  while (remaining > 0 && millis() - lastReadMs < timeoutMs) {
    int available = client.available();
    if (available <= 0) {
      if (!client.connected())
        return false;
      delay(1);
      continue;
    }
    size_t toRead = std::min<uint64_t>(sizeof(buffer), remaining);
    toRead = std::min<size_t>(toRead, static_cast<size_t>(available));
    int read = client.read(buffer, toRead);
    if (read <= 0) {
      delay(1);
      continue;
    }
    body.append(reinterpret_cast<const char *>(buffer),
                static_cast<size_t>(read));
    remaining -= static_cast<uint64_t>(read);
    lastReadMs = millis();
  }
  const bool complete = remaining == 0;
  if (complete)
    client.markHttpRequestBodyConsumed();
  else
    client.requestHttpResponseClose();
  return complete;
}

} // namespace device_transfer
