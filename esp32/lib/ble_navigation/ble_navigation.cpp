#include "../social_riders/social_riders.hpp"
#include "../local_time/local_time.hpp"
#include "../i18n/i18n.hpp"
#include "../apple_media/apple_media_client.hpp"
#include "../apple_media/gatt_table_change.hpp"
#include "../apple_media/music_bond.hpp"
#include "../firmware_update/firmware_metadata_compatibility.hpp"
#include "board_traits.hpp"
#ifdef WAVESHARE_EPAPER_397
#include "epaper_display.hpp"
#endif
#include "power.hpp"
extern Power power;
/**
 * @file ble_navigation.cpp
 * @brief BLE navigation server implementation
 *
 * Handles incoming navigation data from iOS app and triggers map updates.
 */

#include "ble_navigation.hpp"
#include "../utils/src/runtime_ownership.hpp"
#include "../utils/src/startup_constructed.hpp"
#include "../utils/src/task_data_placement.hpp"
#include "../utils/src/runtime_mutex.hpp"

#ifndef FIRMWARE_DIAGNOSTICS
#define FIRMWARE_DIAGNOSTICS 1
#endif
#include "ble_advertising_recovery_policy.hpp"
#include "ble_connection_policy.hpp"
#include "disconnected_shutdown_policy.hpp"
#include "disconnected_timeout_setting.hpp"
#include "ble_disconnect_diagnostics.hpp"
#include "../device_transfer/transfer_link_grace_policy.hpp"
#include "ride_command_admission.hpp"
#include "device_ownership.hpp"
#include "ownership_button_policy.hpp"
#include "ownership_disconnect_policy.hpp"
#include "ble_link_snapshot.hpp"
#include "ble_session_policy.hpp"
#include "ble_link_outbox.hpp"
#include "ownership_ui_dispatch_policy.hpp"
#include "device_screen_protocol.hpp"
#include "gps_input_freshness.hpp"
#include "gps_position_protocol.hpp"
#include "phone_ride_totals.hpp"
#include "../position_source/position_source.hpp"
#include "map_setting_packet.hpp"
#include "map_setting_redraw_policy.hpp"
#include "map_profile_persistence.hpp"
#include "device_capabilities_protocol.hpp"
#include "device_language_setting.hpp"
#include "deferred_notification_dispatch_policy.hpp"
#include "scoped_watch_payload_policy.hpp"
#include "map_transfer_status_chunk_session.hpp"
#include "../map_transfer/map_renderer_status.hpp"
#include "renderer_diagnostics_ble_protocol.hpp"
#include "transfer_control_dispatch.hpp"
#include "map_status_work.hpp"
#include "workout_telemetry_protocol.hpp"
#include "workout_telemetry_runtime.hpp"
#include "ride_automation_protocol.hpp"
#include "ride_automation_runtime.hpp"
#include "ride_delivery_protocol.hpp"
#include "screen_configuration.hpp"
#include "authenticated_workout_telemetry.hpp"
#include "../route_elevation/route_elevation_runtime.hpp"
#if defined(FIRMWARE_DIAGNOSTICS) && FIRMWARE_DIAGNOSTICS
#include "../world_radio/world_radio_runtime.hpp"
#endif
#include "../gps/gps.hpp"
#include "../gui/src/waitingScr.hpp"
#include "../gui/src/globalGuiDef.h"
#include "../gui/src/mapRenderPolicy.hpp"
#include "../maps/src/maps.hpp"
#include "../device_transfer/device_transfer_http.hpp"
#include "../device_debug/device_debug_http.hpp"
#include "../boot_diagnostics/boot_diagnostics.hpp"
#include "../display_power/display_power_policy.hpp"
#include "../display_power/display_power.hpp"
#include "../firmware_metadata/firmware_metadata.hpp"
#include "../firmware_maintenance/firmware_maintenance.hpp"
#include "../firmware_update/firmware_update_http.hpp"
#include "../map_transfer_http/map_transfer_http.hpp"
#include "../map_transfer/map_stream_compiled_trust.hpp"
#include "../map_transfer/map_reader_capabilities.hpp"
#include "../power_metrics/power_metrics.hpp"
#include "../renderer_diagnostics/renderer_diagnostics.hpp"
#include "../ride_diagnostics/ride_diagnostics.hpp"
#include "../ride_diagnostics/ride_diagnostics_control.hpp"
#include "../route_overlay/route_overlay.hpp"
#include "../speaker/speaker.hpp"
#include "../status_json/status_json.hpp"
#include "../ui_scheduler/ui_scheduler.hpp"
#if defined(WAVESHARE_AMOLED_175) || defined(WAVESHARE_AMOLED_206) || defined(WAVESHARE_EPAPER_397)
#include "../waveshare_board/pcf85063.hpp"
#endif
#include <NimBLEDevice.h>
#include <Preferences.h>
#include <ArduinoJson.h>
#include <algorithm>
#include <atomic>
#include <cstdio>
#include <cctype>
#include <cstring>
#include <esp_heap_caps.h>
#include <esp_system.h>
#include <esp_timer.h>
#include <freertos/FreeRTOS.h>
#include <freertos/semphr.h>
#include <freertos/task.h>
#include <host/ble_hs_id.h>
#include <host/ble_gatt.h>
#include <host/ble_hs.h>
#include <host/ble_hs_mbuf.h>
#include <nimble/porting/nimble/include/nimble/nimble_port.h>
#include <mbedtls/md.h>
#include <new>
#include <WiFi.h>

#if !defined(CONFIG_BT_NIMBLE_MAX_CONNECTIONS) || \
    CONFIG_BT_NIMBLE_MAX_CONNECTIONS != (1 + BICINO_TWO_LINK)
#error "NimBLE and the Bicino connection profile disagree"
#endif

#if defined(WAVESHARE_AMOLED_175) || defined(WAVESHARE_AMOLED_206)
static constexpr bool kFirmwareMaintenanceSupported = true;
#else
static constexpr bool kFirmwareMaintenanceSupported = false;
#endif

extern Gps gps;
extern device_transfer::HttpTransferServer deviceTransferHttp;
extern map_transfer::MapTransferHttpServer mapTransferHttp;
extern firmware_update::FirmwareUpdateHttpServer firmwareUpdateHttp;
extern device_debug::DeviceDebugHttp deviceDebugHttp;
extern bool startRemoteDeviceDebugSession();
extern bool stopActiveDeviceTransfer();
extern Maps mapView;
extern Storage storage;

// Global instance
BLENavigationServer bleNavServer;

// Forward declaration of the LVGL-owner map scheduler entry point.
extern void requestMapRender(map_render_policy::Reason reason);
extern void applyDeviceScreenSettings();
extern void applyDeviceScreenConfiguration();
extern screen_configuration_protocol::ScreenActivationResult
activateMainScreen(const screen_configuration_protocol::ActivationRequest &request,
                   uint32_t &activeInstanceID, uint8_t &activeType);
extern void appScreenActivationActivity();
extern bool isMapScreenActive();
extern bool isMapGuidanceScreenActive();

// NavigationData struct is now in ble_navigation.hpp

// Map rendering settings moved to header for external access
// Global map render settings (accessible from maps.cpp)
MapRenderSettings mapRenderSettings;
static constexpr bool supportsNavigationMotion =
    board::display::navigationMapMotion && map_profile_protocol::STABLE_CAMERA_ENABLED;
static std::atomic<bool> navigationBatterySaving{false};

bool mapNavigationBatterySavingEnabled() {
  return navigationBatterySaving.load();
}

// NVS Preferences for persistent settings
static Preferences settingsPrefs;

// Global navigation data
static runtime_ownership::Snapshot<NavigationData,
                                   runtime_ownership::CriticalSection> currentNavData;
static std::atomic<int16_t> phoneBatteryLevelPercent{-1};
static std::atomic<bool> phoneBatteryCharging{false};
// Setting 41, written where map settings are applied and read by the LVGL
// task.
static std::atomic<int32_t> localTimeSetting{local_time::UNKNOWN};
static std::atomic<bool> bleSessionAuthenticated{false};
static bool bleSessionUsesIndependentMapProfiles = false;
static bool bleSessionSupportsStreetLabels = false;
static bool bleSessionSupports3DBuildings = false;
static bool bleSessionSupportsMapNavigationOrientation = false;
static std::atomic<bool> bleSessionSupportsExplicitInvalidGpsHeading{false};
static std::atomic<bool> bleSessionSupportsRendererDiagnostics{false};
static std::atomic<bool> bleSessionSupportsRendererBenchmarkSample{false};
static std::atomic<bool> bleSessionSupportsRideDiagnostics{false};
static std::atomic<bool> bleSessionSupportsRideDeliveryAck{false};
static std::atomic<bool> bleSessionSupportsWorkoutZones{false};
static std::atomic<bool> bleSessionSupportsGroupRiders{false};
static std::atomic<bool> bleSessionSupportsRouteElevation{false};
static std::atomic<bool> bleSessionSupportsRouteReferenceTrack{false};

// RTK1 belongs to one authenticated owner session. Whenever that session
// ends, the track goes with it: the phone resends the current track after it
// reconnects, so a stale saved-route line never outlives its detour.
static void resetRouteReferenceTrackSession() {
  if constexpr (RouteReferenceTrack::ENABLED) {
    if (routeReferenceTrack.clear())
      ui_scheduler::notify(ui_scheduler::WakeReason::Ble);
  }
}

// Writes arrive one at a time on the NimBLE host task, so one static frame
// keeps the 392-byte decode off that task's 8 KiB stack and out of every
// other packet's onWrite frame. Builds without the feature never call it.
[[maybe_unused]] [[gnu::noinline]] static void
applyRouteReferenceTrackFrame(const uint8_t *data, size_t len) {
  static route_reference_track_protocol::Frame frame;
  route_reference_track_protocol::parseInto(data, len, frame);
  if (frame.kind != route_reference_track_protocol::FrameKind::Clear &&
      frame.kind != route_reference_track_protocol::FrameKind::Set) {
    // Malformed or unknown-version frames keep the previous track.
    Serial.println("BLE: Rejected route reference track frame");
    return;
  }
  if (routeReferenceTrack.apply(frame)) {
    Serial.printf("BLE: route reference track %s (%u points)\n",
                  frame.kind == route_reference_track_protocol::FrameKind::Clear
                      ? "cleared" : "set",
                  static_cast<unsigned>(frame.count));
    ui_scheduler::notify(ui_scheduler::WakeReason::Ble);
  }
}
#if defined(FIRMWARE_DIAGNOSTICS) && FIRMWARE_DIAGNOSTICS
static std::atomic<bool> bleSessionSupportsWorldRadio{false};
#endif
// Captured while the ownership mutex is held by the accepted ride write. The
// application ACK path runs in the same NimBLE callback and must never fall
// back to lease generation zero merely because another task briefly owns the
// mutex.
static std::atomic<uint32_t> rideDeliveryLeaseGenerationSnapshot{0};
static std::atomic<uint32_t> ridePayloadGeneration{1};
static StartupConstructed<ride_delivery_protocol::GroupTracker>
    rideDeliveryTrackerStorage;
static ride_delivery_protocol::GroupTracker &rideDeliveryTracker =
    rideDeliveryTrackerStorage.value;
static portMUX_TYPE rideDeliveryTrackerMux = portMUX_INITIALIZER_UNLOCKED;
static std::atomic<uint32_t> lastRendererMetricsRequestMs{0};
static std::atomic<uint32_t> lastRendererWindowRequestMs{0};
static std::atomic<uint8_t> lastRendererWindowRequestProfile{
    renderer_diagnostics_ble_protocol::CURRENT_PROFILE};
static std::atomic<uint32_t> lastRideDiagnosticsGpsLogMs{0};
static portMUX_TYPE rendererWindowRequestMux = portMUX_INITIALIZER_UNLOCKED;
static renderer_diagnostics_ble_protocol::WindowRequest
    pendingRendererWindowRequest;
static bool rendererWindowRequestPending = false;
static constexpr uint8_t CAPABILITY_EXTENDED_MAP_VISIBILITY =
    map_profile_protocol::EXTENDED_VISIBILITY_CAPABILITY_MASK;
static constexpr uint8_t CAPABILITY_BATTERY_STATUS_SCREEN = 1 << 5;
static char pendingAuthNonce[33] = "";
static NimBLECharacteristic *authCharacteristic = nullptr;
static NimBLECharacteristic *mapTransferStatusCharacteristic = nullptr;
static map_transfer_status_protocol::ChunkTransmission
    pendingMapTransferStatusChunks;
static ble_link_snapshot::Recipient pendingMapTransferStatusRecipient{};
static std::atomic<bool> pendingMapTransferStatusContinuation{false};
static bool pendingMapTransferStatusRefresh = false;
static std::atomic<bool> pendingMapAvailabilityStatus{false};
static map_transfer_status_protocol::ChunkTransmission
    pendingDeviceTransferStatusChunks;
static ble_link_snapshot::Recipient pendingDeviceTransferStatusRecipient{};
static std::atomic<bool> pendingDeviceTransferStatusContinuation{false};
// Only the Arduino owner task touches the chunk stream and this refresh bit.
static bool pendingDeviceTransferStatusRefresh = false;
static map_status_work::Mailbox mapStorageWork;
// Arduino-task owned: a map entry whose compact DRDY message is still owed.
static bool pendingMapSessionReady = false;
static ble_link_snapshot::Recipient pendingMapSessionReadyRecipient{};
static uint32_t pendingMapSessionReadySinceMs = 0;
static map_transfer_status_protocol::ChunkTransmission
    pendingRendererDiagnosticsChunks;
static ble_link_snapshot::Recipient pendingRendererDiagnosticsRecipient{};
static std::atomic<bool> pendingRendererDiagnosticsContinuation{false};
static runtime_ownership::Snapshot<BLEDebugStats,
                                   runtime_ownership::CriticalSection> bleDebugStats;
static gps_input_freshness::State gpsFreshnessState;
static_assert(BLE_HS_CONN_HANDLE_NONE == ble_link_snapshot::kNoHandle);
// NimBLE delivers the GAP disconnect reason only through its event listener,
// which the host calls before the server callback (`ble_gap_conn_broken`).
// The listener keeps the last reason and handle; `onDisconnect` pairs them
// with the active link and `disconnectActive()` records them.
static std::atomic<int32_t> lastGapDisconnectReason{0};
static std::atomic<uint16_t> lastGapDisconnectHandle{BLE_HS_CONN_HANDLE_NONE};
static void updateLinkSecurity(ble_gap_event *event);

static int bleGapEventListener(ble_gap_event *event, void *) {
  if (event != nullptr && event->type == BLE_GAP_EVENT_DISCONNECT) {
    lastGapDisconnectReason.store(event->disconnect.reason,
                                  std::memory_order_release);
    lastGapDisconnectHandle.store(event->disconnect.conn.conn_handle,
                                  std::memory_order_release);

  }
  apple_media::onGapEvent(event);
  updateLinkSecurity(event);
  apple_media::onGattTableGapEvent(event);
  return 0;
}

static void rebindTransferAfterLinkGrace();

static void recordTransferLinkGrace(const char *phase, uint32_t durationMs) {
  char fields[64] = {};
  const int written =
      std::snprintf(fields, sizeof(fields),
                    "{\"phase\":\"%s\",\"durationMs\":%lu}", phase,
                    static_cast<unsigned long>(durationMs));
  if (written > 0 && static_cast<size_t>(written) < sizeof(fields)) {
    (void)ride_diagnostics::record(ride_diagnostics::Level::Info, "transfer",
                                   "ble_link_grace", fields);
  }
}

// ---------------------------------------------------------------------------
// NimBLE host-task liveness probes.
//
// A phone write is answered only after the host task has run the
// characteristic callback. A write the phone gives up on after 15 s while the
// link stays up is therefore a callback or the controller hand-off blocking
// the host task, a host task starved of CPU, or a radio that never carried
// the write. The probes below tell those apart from existing field keys only:
// `ble host_activity` (a callback or the notification hand-off held the host
// task for 100 ms or more), `ble lock_wait` (a mutex wait on a BLE or
// transfer path) and `ble host_heartbeat` (the host task's own scheduling
// latency, measured through NimBLE's event queue).
// ---------------------------------------------------------------------------
static constexpr uint32_t kHostProbeReportMs = 100;
static constexpr uint32_t kHostProbeWarningMs = 1000;
// What the host task is doing right now (a callback site, "notify" while a
// notification is handed to the controller, or "idle"), and the last thing it
// finished; both are string literals, read by the heartbeat timer task.
static std::atomic<const char *> nimbleHostActivity{"idle"};
static std::atomic<const char *> nimbleHostActivityLast{"idle"};
// The NimBLE host task, learned from the first heartbeat it handles.
static std::atomic<TaskHandle_t> nimbleHostTask{nullptr};
// Largest heartbeat latency, beats handled and longest host-task activity
// while a transfer session is enabled: written by the host task, reset and
// reported by the loop task (`ble host_heartbeat` phase `transfer_summary`).
// A summary is a measurement even when no threshold record fired.
static std::atomic<uint32_t> transferWindowMaxBeatMs{0};
static std::atomic<uint32_t> transferWindowBeats{0};
static std::atomic<uint32_t> transferWindowMaxActivityMs{0};
static std::atomic<const char *> transferWindowMaxActivitySite{"none"};

// Until the host task is known every caller counts as it; afterwards only the
// host task marks activity, so a scope entered on another task can neither
// corrupt the activity nor be reported as host-task time.
static bool onNimbleHostTask() {
  const TaskHandle_t host = nimbleHostTask.load(std::memory_order_acquire);
  return host == nullptr || host == xTaskGetCurrentTaskHandle();
}

static ride_diagnostics::Level hostProbeLevel(uint32_t durationMs) {
  return durationMs >= kHostProbeWarningMs ? ride_diagnostics::Level::Warning
                                           : ride_diagnostics::Level::Info;
}

// Probe records are captured where they happen (on the host task, on the
// esp_timer task, under a mutex) into this ring and written by the loop task
// from process(). No probe therefore enters the recorder under a lock, on
// the host task or on the esp_timer task; `eventUptimeMs` carries the
// capture time. A full ring counts drops and reports them once drained.
struct ProbeRecord {
  ride_diagnostics::Level level;
  const char *category;
  const char *event;
  char fields[176];
};
static constexpr uint8_t kProbeMailboxCapacity = 8;
static ProbeRecord probeMailbox[kProbeMailboxCapacity];
static uint8_t probeMailboxHead = 0;
static uint8_t probeMailboxCount = 0;
static uint32_t probeMailboxDrops = 0;
static portMUX_TYPE probeMailboxMux = portMUX_INITIALIZER_UNLOCKED;

static void queueProbeRecord(ride_diagnostics::Level level,
                             const char *category, const char *event,
                             const char *fields) {
  portENTER_CRITICAL(&probeMailboxMux);
  if (probeMailboxCount < kProbeMailboxCapacity) {
    ProbeRecord &slot = probeMailbox[static_cast<uint8_t>(
        (probeMailboxHead + probeMailboxCount) % kProbeMailboxCapacity)];
    slot.level = level;
    slot.category = category;
    slot.event = event;
    std::strncpy(slot.fields, fields, sizeof(slot.fields) - 1);
    slot.fields[sizeof(slot.fields) - 1] = '\0';
    ++probeMailboxCount;
  } else {
    ++probeMailboxDrops;
  }
  portEXIT_CRITICAL(&probeMailboxMux);
  ui_scheduler::notify(ui_scheduler::WakeReason::Ble);
}

// Loop task only.
static void drainProbeRecords() {
  for (;;) {
    ProbeRecord record;
    uint32_t drops = 0;
    portENTER_CRITICAL(&probeMailboxMux);
    const bool have = probeMailboxCount > 0;
    if (have) {
      record = probeMailbox[probeMailboxHead];
      probeMailboxHead =
          static_cast<uint8_t>((probeMailboxHead + 1) % kProbeMailboxCapacity);
      --probeMailboxCount;
    } else {
      drops = probeMailboxDrops;
      probeMailboxDrops = 0;
    }
    portEXIT_CRITICAL(&probeMailboxMux);
    if (!have) {
      if (drops != 0) {
        char fields[48] = {};
        const int written =
            std::snprintf(fields, sizeof(fields), "{\"droppedCount\":%lu}",
                          static_cast<unsigned long>(drops));
        if (written > 0 && static_cast<size_t>(written) < sizeof(fields)) {
          (void)ride_diagnostics::record(ride_diagnostics::Level::Warning,
                                         "ble", "probe_dropped", fields);
        }
      }
      return;
    }
    (void)ride_diagnostics::record(record.level, record.category,
                                   record.event, record.fields);
  }
}

static const char *taskNameOf(TaskHandle_t task) {
  if (task == nullptr) return "none";
  const char *name = pcTaskGetName(task);
  return name == nullptr ? "unknown" : name;
}

static void recordHostActivity(const char *site, uint32_t durationMs) {
  char fields[112] = {};
  const int written = std::snprintf(
      fields, sizeof(fields),
      "{\"phase\":\"%s\",\"durationMs\":%lu,\"eventUptimeMs\":%lu}", site,
      static_cast<unsigned long>(durationMs),
      static_cast<unsigned long>(millis()));
  if (written > 0 && static_cast<size_t>(written) < sizeof(fields)) {
    queueProbeRecord(hostProbeLevel(durationMs), "ble", "host_activity",
                     fields);
  }
}

// Marks what the host task is doing for the heartbeat and records the span
// when it took 100 ms or more. Scopes nest: the innermost site is the one the
// heartbeat reports.
class HostActivityScope {
public:
  explicit HostActivityScope(const char *site)
      : site_(site), startedMs_(millis()), active_(onNimbleHostTask()),
        previous_(active_ ? nimbleHostActivity.exchange(
                                site, std::memory_order_acq_rel)
                          : nullptr) {}
  ~HostActivityScope() {
    if (!active_) return;
    nimbleHostActivity.store(previous_, std::memory_order_release);
    nimbleHostActivityLast.store(site_, std::memory_order_release);
    const uint32_t durationMs = millis() - startedMs_;
    if (durationMs >
        transferWindowMaxActivityMs.load(std::memory_order_relaxed)) {
      transferWindowMaxActivityMs.store(durationMs, std::memory_order_relaxed);
      transferWindowMaxActivitySite.store(site_, std::memory_order_relaxed);
    }
    if (durationMs >= kHostProbeReportMs) recordHostActivity(site_, durationMs);
  }
  HostActivityScope(const HostActivityScope &) = delete;
  HostActivityScope &operator=(const HostActivityScope &) = delete;

private:
  const char *site_;
  uint32_t startedMs_;
  bool active_;
  const char *previous_;
};

static void recordLockWait(const char *site, uint32_t waitedMs,
                           TaskHandle_t holder, bool taken) {
  char fields[160] = {};
  const int written = std::snprintf(
      fields, sizeof(fields),
      "{\"phase\":\"%s\",\"durationMs\":%lu,\"state\":\"%s\","
      "\"reason\":\"%s\",\"eventUptimeMs\":%lu}",
      site, static_cast<unsigned long>(waitedMs), taskNameOf(holder),
      taken ? "waited" : "timeout", static_cast<unsigned long>(millis()));
  if (written > 0 && static_cast<size_t>(written) < sizeof(fields)) {
    queueProbeRecord(taken ? hostProbeLevel(waitedMs)
                           : ride_diagnostics::Level::Warning,
                     "ble", "lock_wait", fields);
  }
}

// Takes a mutex like xSemaphoreTake and records a wait of 100 ms or more with
// the task that held the mutex when the wait began.
static bool takeTrackedMutex(SemaphoreHandle_t mutex, TickType_t waitTicks,
                             const char *site) {
  if (mutex == nullptr) return false;
  if (xSemaphoreTake(mutex, 0) == pdTRUE) return true;
  const TaskHandle_t holder = xSemaphoreGetMutexHolder(mutex);
  const uint32_t startedMs = millis();
  const bool taken = xSemaphoreTake(mutex, waitTicks) == pdTRUE;
  const uint32_t waitedMs = millis() - startedMs;
  if (waitedMs >= kHostProbeReportMs)
    recordLockWait(site, waitedMs, holder, taken);
  return taken;
}

// Host-task heartbeat: once a second the esp_timer task posts an event to
// NimBLE's default event queue, which only the host task drains. The
// handler's delay is the host task's scheduling latency, whatever the cause.
// `ble host_heartbeat` records `late` (handled 500 ms or more after the
// post), `stalled` (still unhandled a second after the post; recorded once,
// with what the host task was doing) and `resumed` (the stalled beat finally
// handled): `latencyMs` is the post-to-handler delay, `durationMs` the CPU
// time the host task consumed meanwhile (near zero while blocked or starved)
// and `state` the activity observed when the stall was recorded, or the last
// activity the host task finished before a late beat.
// The host task's CPU time is read from FreeRTOS run-time statistics; both
// Waveshare profiles keep them on the microsecond esp_timer clock. A build
// without that clock omits `durationMs` instead of reporting zero.
#if defined(CONFIG_FREERTOS_GENERATE_RUN_TIME_STATS) && \
    defined(CONFIG_FREERTOS_RUN_TIME_STATS_USING_ESP_TIMER)
#define BLE_HOST_RUN_TIME_AVAILABLE 1
#else
#define BLE_HOST_RUN_TIME_AVAILABLE 0
#endif
static struct ble_npl_event hostHeartbeatEvent;
static esp_timer_handle_t hostHeartbeatTimer = nullptr;
static std::atomic<uint32_t> hostHeartbeatPostedMs{0}; // 0: none in flight
static std::atomic<uint32_t> hostHeartbeatRunTimeAtPostUs{0};
static std::atomic<bool> hostHeartbeatRunTimeKnown{false};
static std::atomic<bool> hostHeartbeatStalled{false};
static std::atomic<bool> hostHeartbeatStartedRecorded{false};
static std::atomic<const char *> hostHeartbeatStallActivity{"idle"};
static constexpr uint64_t kHostHeartbeatPeriodUs = 1000000;
static constexpr uint32_t kHostHeartbeatLateMs = 500;
static constexpr uint32_t kHostHeartbeatStallMs = 1000;

static uint32_t nimbleHostRunTimeUs() {
#if BLE_HOST_RUN_TIME_AVAILABLE
  const TaskHandle_t task = nimbleHostTask.load(std::memory_order_acquire);
  if (task == nullptr) return 0;
  TaskStatus_t status = {};
  vTaskGetInfo(task, &status, pdFALSE, eInvalid);
  return static_cast<uint32_t>(status.ulRunTimeCounter);
#else
  return 0;
#endif
}

static uint32_t hostHeartbeatRanUs() {
  if (!hostHeartbeatRunTimeKnown.load(std::memory_order_acquire)) return 0;
  return nimbleHostRunTimeUs() -
         hostHeartbeatRunTimeAtPostUs.load(std::memory_order_acquire);
}

static void recordHostHeartbeat(const char *phase, uint32_t latencyMs,
                                uint32_t ranUs, const char *activity) {
  char fields[160] = {};
#if BLE_HOST_RUN_TIME_AVAILABLE
  const int written = std::snprintf(
      fields, sizeof(fields),
      "{\"phase\":\"%s\",\"latencyMs\":%lu,\"durationMs\":%lu,"
      "\"state\":\"%s\",\"eventUptimeMs\":%lu}",
      phase, static_cast<unsigned long>(latencyMs),
      static_cast<unsigned long>(ranUs / 1000),
      activity == nullptr ? "idle" : activity,
      static_cast<unsigned long>(millis()));
#else
  (void)ranUs;
  const int written = std::snprintf(
      fields, sizeof(fields),
      "{\"phase\":\"%s\",\"latencyMs\":%lu,\"state\":\"%s\","
      "\"eventUptimeMs\":%lu}",
      phase, static_cast<unsigned long>(latencyMs),
      activity == nullptr ? "idle" : activity,
      static_cast<unsigned long>(millis()));
#endif
  if (written > 0 && static_cast<size_t>(written) < sizeof(fields)) {
    queueProbeRecord(hostProbeLevel(latencyMs), "ble", "host_heartbeat",
                     fields);
  }
}

// Runs on the NimBLE host task.
static void hostHeartbeatEventHandler(struct ble_npl_event *event) {
  (void)event;
  nimbleHostTask.store(xTaskGetCurrentTaskHandle(), std::memory_order_release);
  const uint32_t postedMs =
      hostHeartbeatPostedMs.load(std::memory_order_acquire);
  if (postedMs == 0) return;
  const uint32_t latencyMs = millis() - postedMs;
  const uint32_t ranUs = hostHeartbeatRanUs();
  const bool stalled =
      hostHeartbeatStalled.exchange(false, std::memory_order_acq_rel);
  hostHeartbeatPostedMs.store(0, std::memory_order_release);
  transferWindowBeats.fetch_add(1, std::memory_order_relaxed);
  if (latencyMs > transferWindowMaxBeatMs.load(std::memory_order_relaxed))
    transferWindowMaxBeatMs.store(latencyMs, std::memory_order_relaxed);
  // Once per boot: the timer runs, the host task drains NimBLE's queue and the
  // probe ring reaches the recorder, so silence afterwards is a measurement.
  if (!hostHeartbeatStartedRecorded.exchange(true, std::memory_order_acq_rel))
    recordHostHeartbeat("started", latencyMs, ranUs, "idle");
  if (stalled) {
    recordHostHeartbeat(
        "resumed", latencyMs, ranUs,
        hostHeartbeatStallActivity.load(std::memory_order_acquire));
  } else if (latencyMs >= kHostHeartbeatLateMs) {
    recordHostHeartbeat("late", latencyMs, ranUs,
                        nimbleHostActivityLast.load(std::memory_order_acquire));
  }
}

// Runs on the esp_timer task; never more than one beat is in flight.
static void hostHeartbeatTimerHandler(void *) {
  const uint32_t nowMs = millis();
  const uint32_t postedMs =
      hostHeartbeatPostedMs.load(std::memory_order_acquire);
  if (postedMs != 0) {
    const uint32_t ageMs = nowMs - postedMs;
    if (ageMs >= kHostHeartbeatStallMs &&
        !hostHeartbeatStalled.exchange(true, std::memory_order_acq_rel)) {
      const char *activity =
          nimbleHostActivity.load(std::memory_order_acquire);
      hostHeartbeatStallActivity.store(activity, std::memory_order_release);
      recordHostHeartbeat("stalled", ageMs, hostHeartbeatRanUs(), activity);
    }
    return;
  }
  hostHeartbeatRunTimeKnown.store(
      nimbleHostTask.load(std::memory_order_acquire) != nullptr,
      std::memory_order_release);
  hostHeartbeatRunTimeAtPostUs.store(nimbleHostRunTimeUs(),
                                     std::memory_order_release);
  hostHeartbeatStalled.store(false, std::memory_order_release);
  hostHeartbeatPostedMs.store(nowMs == 0 ? 1 : nowMs,
                              std::memory_order_release);
  ble_npl_eventq_put(nimble_port_get_dflt_eventq(), &hostHeartbeatEvent);
}

// Loop task only: opens a measurement window when a transfer session is
// enabled and reports it when the session ends.
static bool transferWindowOpen = false;

static void observeTransferWindow(bool sessionEnabled) {
  if (sessionEnabled == transferWindowOpen) return;
  transferWindowOpen = sessionEnabled;
  if (sessionEnabled) {
    transferWindowMaxBeatMs.store(0, std::memory_order_relaxed);
    transferWindowBeats.store(0, std::memory_order_relaxed);
    transferWindowMaxActivityMs.store(0, std::memory_order_relaxed);
    transferWindowMaxActivitySite.store("none", std::memory_order_relaxed);
    return;
  }
  const char *site =
      transferWindowMaxActivitySite.load(std::memory_order_relaxed);
  char fields[176] = {};
  const int written = std::snprintf(
      fields, sizeof(fields),
      "{\"phase\":\"transfer_summary\",\"latencyMs\":%lu,"
      "\"durationMs\":%lu,\"state\":\"%s\",\"sampleCount\":%lu}",
      static_cast<unsigned long>(
          transferWindowMaxBeatMs.load(std::memory_order_relaxed)),
      static_cast<unsigned long>(
          transferWindowMaxActivityMs.load(std::memory_order_relaxed)),
      site == nullptr ? "none" : site,
      static_cast<unsigned long>(
          transferWindowBeats.load(std::memory_order_relaxed)));
  if (written > 0 && static_cast<size_t>(written) < sizeof(fields)) {
    (void)ride_diagnostics::record(ride_diagnostics::Level::Info, "ble",
                                   "host_heartbeat", fields);
  }
}

static void startHostHeartbeat() {
  if (hostHeartbeatTimer != nullptr) return;
  ble_npl_event_init(&hostHeartbeatEvent, hostHeartbeatEventHandler, nullptr);
  esp_timer_create_args_t args = {};
  args.callback = hostHeartbeatTimerHandler;
  args.arg = nullptr;
  args.dispatch_method = ESP_TIMER_TASK;
  args.name = "ble_host_beat";
  args.skip_unhandled_events = true;
  if (esp_timer_create(&args, &hostHeartbeatTimer) != ESP_OK) {
    hostHeartbeatTimer = nullptr;
    return;
  }
  if (esp_timer_start_periodic(hostHeartbeatTimer, kHostHeartbeatPeriodUs) !=
      ESP_OK) {
    esp_timer_delete(hostHeartbeatTimer);
    hostHeartbeatTimer = nullptr;
  }
}

// Start of the unauthenticated client's window (ble_connection_policy): set
// when a link is accepted, and under the ownership lock when CONFIRM registers
// ownership on it, in the same critical section that clears the pairing.
// The ownership mutex precedes this lock. No registry visitor may acquire
// ownership, enter NimBLE or call a storage or UI function.
using Link = ble_link_snapshot::Link;
using LinkKey = ble_link_snapshot::Key;
using LinkRole = ble_link_snapshot::Role;
using Recipient = ble_link_snapshot::Recipient;
using Registry = ble_link_snapshot::Registry;
static ble_link_snapshot::Registry linkRegistry;
static StaticSemaphore_t linkRegistryMutexStorage;
static SemaphoreHandle_t linkRegistryMutex = nullptr;

template <typename Use>
static bool withLinkRegistry(TickType_t wait, Use use) {
  if (linkRegistryMutex == nullptr) {
    use(linkRegistry);
    return true;
  }
  if (xSemaphoreTake(linkRegistryMutex, wait) != pdTRUE) return false;
  use(linkRegistry);
  xSemaphoreGive(linkRegistryMutex);
  return true;
}

template <typename Select>
static Link readLink(Select select) {
  Link copy;
  withLinkRegistry(portMAX_DELAY, [&](Registry &r) { copy = select(r); });
  return copy;
}
static Link lookupLink(LinkKey key) {
  return readLink([&](const Registry &r) { return r.find(key); });
}
static Link callbackLink(uint16_t handle) {
  return readLink([&](const Registry &r) { return r.find(handle); });
}
static Link ownerLink() {
  return readLink([](const Registry &r) { return r.byRole(LinkRole::Owner); });
}
static Link writerLink() {
  return readLink([](const Registry &r) { return r.writer(); });
}
static Link representativeLink() {
  return readLink([](const Registry &r) {
    const auto owner = r.byRole(LinkRole::Owner);
    return owner.connected ? owner : r.current();
  });
}

static std::atomic<bool> twoLinkAvailable{false};
static std::atomic<bool> ownershipStateValidSnapshot{false};
static std::atomic<bool> watchRegistered{false};
static std::atomic<uint32_t> fastRecoveryStartedMs{0};
static std::atomic<bool> advertisingChanged{false};
static ble_session_policy::Advertising desiredAdvertising() {
  using namespace ble_session_policy;
  Advertising mode = Advertising::Off;
  const auto start = fastRecoveryStartedMs.load();
  const bool fast = start && millis() - start < kFastRecoveryMs;
  withLinkRegistry(portMAX_DELAY, [&](const Registry &r) {
    mode = advertising(r, twoLinkAvailable.load(), watchRegistered.load(), fast);
  });
  return mode;
}
static void refreshLinkAdvertising();
static bool ownerOperationBusy();
static void endOwnerTransport(bool requested);
static void resetOwnerCapabilities();

static uint64_t peerKey(const ble_addr_t &address) {
  uint64_t key = static_cast<uint64_t>(address.type & 1U) << 48;
  for (size_t i = 0; i < 6; ++i) {
    key |= static_cast<uint64_t>(address.val[i]) << (8 * i);
  }
  return key;
}
#if BLE_RADIO_CHARACTERIZATION
static std::atomic<bool> radioNavigationActive{false};
static std::atomic<bool> radioUserWakePending{false};
static std::atomic<uint8_t> radioAdvertisingMode{
    static_cast<uint8_t>(ble_radio_policy::AdvertisingMode::Default)};
static std::atomic<uint32_t> radioAdvertisingModeStartedMs{0};
static std::atomic<uint8_t> radioRequestedConnectionProfile{
    static_cast<uint8_t>(ble_radio_policy::ConnectionProfile::Unset)};
#endif
static constexpr uint8_t kNavigationSubscription = 1;
static constexpr uint8_t kAutomationSubscription = 2;
static constexpr uint8_t kAuthSubscription = 4;
static constexpr uint8_t kScreenSubscription = 8;
static constexpr uint8_t kRouteSubscription = 16;
static std::atomic<uint32_t> lastConnectionParameterSampleMs{0};
struct RadioDebugSnapshot {
  bool connectionParametersValid = false;
  uint16_t connectionIntervalUnits = 0;
  uint16_t connectionLatency = 0;
  uint16_t supervisionTimeoutUnits = 0;
  uint32_t connectionParameterSampleCount = 0;
  uint32_t lastConnectionParameterSampleMs = 0;
  ble_radio_policy::AdvertisingMode advertisingMode =
      ble_radio_policy::AdvertisingMode::Default;
  ble_radio_policy::ConnectionProfile requestedConnectionProfile =
      ble_radio_policy::ConnectionProfile::Unset;
};
static RadioDebugSnapshot radioDebugSnapshot;
static portMUX_TYPE radioDebugMux = portMUX_INITIALIZER_UNLOCKED;
static device_ownership::DeviceOwnership deviceOwnership;
static bool deviceOwnershipReady = false;
static bool ownershipPairingActiveSnapshot = false;
static StaticSemaphore_t deviceOwnershipMutexStorage;
static SemaphoreHandle_t deviceOwnershipMutex = nullptr;
static StaticSemaphore_t notificationTransportMutexStorage;
static SemaphoreHandle_t notificationTransportMutex = nullptr;
// NimBLE characteristic callbacks run on the pinned host task. Keep those
// callbacks bounded: authenticated notifications are protected there, then
// handed to NimBLE's own event queue for the actual notify call after the
// incoming ATT event has released the host mutex. The Arduino/LVGL loop never
// calls NimBLE transport APIs directly.
// BEGIN deferred notification queue
using NotificationKind = ble_link_outbox::Kind;
constexpr size_t kDeferredNotificationBytes = ble_link_outbox::payloadBytes;
using NotificationQueues = ble_link_outbox::Queues<NimBLECharacteristic,
                                                    CONFIG_BT_NIMBLE_MAX_CONNECTIONS>;
using DeferredNotification = NotificationQueues::Frame;
static StartupConstructed<NotificationQueues> deferredNotificationsStorage;
static auto &notificationQueues = deferredNotificationsStorage.value;
static portMUX_TYPE deferredNotificationMux = portMUX_INITIALIZER_UNLOCKED;
// END deferred notification queue
// Session transitions and sends run on the NimBLE host. Other producers hold
// deviceOwnershipMutex through enqueue, including physical pairing approval.
// Never take the ownership lock or call the host while holding the ring mux.
static void retireLinkNotifications(LinkKey link) {
  portENTER_CRITICAL(&deferredNotificationMux);
  notificationQueues.retire(link);
  portEXIT_CRITICAL(&deferredNotificationMux);
}
static struct ble_npl_event deferredNotificationEvent;
static std::atomic<bool> deferredNotificationEventReady{false};
static std::atomic<bool> deferredNotificationEventPending{false};
// Keep at most one copy of the deferred event queued or executing. NimBLE's
// event object's internal queued bit is not an application-level ownership
// gate and can race the owner task with the pinned host task.
static std::atomic<bool> deferredNotificationEventScheduled{false};
static std::atomic<TaskHandle_t> nimbleCallbackTask{nullptr};
static std::atomic<bool> shutdownWritesClosed{false};
static std::atomic<uint32_t> shutdownWritesInFlight{0};
// Closing idle admission and entering a callback must be mutually exclusive.
// A write, connect, or disconnect can also finish between draining inputs and
// sampling activity.
static portMUX_TYPE idleAdmissionMux = portMUX_INITIALIZER_UNLOCKED;
static std::atomic<uint32_t> completedBleWrites{0};
static_assert(disconnected_shutdown_policy::Link::kMaxSlots ==
                  ble_link_snapshot::kMaxLinks,
              "idle shutdown admission slots must match BLE link capacity");
static disconnected_shutdown_policy::Link idleShutdownLink;
static std::atomic<uint32_t> deferredNotificationDrops{0};
static StaticSemaphore_t diagnosticsSessionMutexStorage;
static SemaphoreHandle_t diagnosticsSessionMutex = nullptr;
static std::atomic<bool> ownershipAdvertisingDirty{false};
static std::atomic<bool> ownershipRestartRequested{false};
static std::atomic<uint32_t> ownershipRestartRequestedMs{0};

static void requestOwnershipDisconnect(LinkKey link,
    ble_disconnect_diagnostics::LocalCause cause, uint32_t holdMs = 0) {
  withLinkRegistry(portMAX_DELAY, [&](Registry &r) {
    r.update(link, [&](Link &s) {
      if (s.closing) return;
      s.closing = true;
      s.closeAt = millis() + holdMs;
      s.localCause = static_cast<uint8_t>(cause);
    });
  });
  ui_scheduler::notify(ui_scheduler::WakeReason::Ble);
}
static portMUX_TYPE ownershipUiMux = portMUX_INITIALIZER_UNLOCKED;
static bool ownershipUiUpdatePending = false;
static bool ownershipUiClaimed = false;
static bool ownershipUiConnected = false;
static bool ownershipUiAuthenticated = false;
static bool ownershipUiPairingActive = false;
static bool ownershipUiPairingConfirmedOnDevice = false;
static uint32_t ownershipUiPairingCode = 0;
static uint32_t ownershipUiPairingGeneration = 0;
static ownership_button_policy::ComparisonRenderGate
    ownershipComparisonRenderGate;
static ble_transfer::PendingRequest pendingTransferControl;
static portMUX_TYPE pendingTlsRotationMux = portMUX_INITIALIZER_UNLOCKED;
static char pendingTlsRotationFingerprint[
    device_transfer::TLS_CERTIFICATE_SHA256_HEX_BYTES + 1] = "";
static std::atomic<bool> diagnosticsSessionStartInProgress{false};
static std::atomic<uint32_t> diagnosticsSessionStartGeneration{0};
static std::atomic<uint32_t> diagnosticsSessionActiveGeneration{0};
// The main-loop owner reclaims the completed internal-stack task before
// admitting Wi-Fi. Self deletion leaves that RAM pending idle-task cleanup.
static TaskHandle_t diagnosticsSessionStartTaskHandle = nullptr;
static std::atomic<bool> diagnosticsSessionPreparationComplete{false};
static ride_diagnostics::transfer_policy::StoragePreparation diagnosticsStorageResult{};
static ride_diagnostics::transfer_policy::SealPreparation diagnosticsSealResult{};
static portMUX_TYPE destinationPickerMux = portMUX_INITIALIZER_UNLOCKED;
static StartupConstructed<DestinationCatalogSnapshot> destinationCatalogStorage;
static DestinationCatalogSnapshot &destinationCatalog =
    destinationCatalogStorage.value;
static DestinationPickerStatusSnapshot destinationPickerStatus;
static destination_picker_protocol::CatalogReassembler destinationCatalogReassembler;
static StaticSemaphore_t destinationCatalogReassemblerMutexStorage;
static SemaphoreHandle_t destinationCatalogReassemblerMutex = nullptr;
static bool destinationRequestPending = false;
static uint32_t destinationRequestStartedMs = 0;
static uint32_t destinationStatusUpdatedMs = 0;

// Main-task outgoing streams retain the original session, including
// across a same-handle owner reauthentication.
static Recipient screenReplyTarget{};
static std::atomic<bool> screenCommitPending{false};
static std::atomic<bool> transferControlApplying{false};

struct PendingScreenConfigurationControl {
  Recipient source{};
  screen_configuration_protocol::MusicEdit music{};
  bool supportsMapDetails = false;
  bool snapshotRequested = false;
  uint32_t snapshotRequestID = 0;
  bool uploadReady = false;
  uint32_t uploadRequestID = 0;
  uint32_t baseRevision = 0;
  std::size_t documentLength = 0;
  uint32_t rejectedRequestID = 0;
  screen_configuration::CommitResult rejectedResult =
      screen_configuration::CommitResult::Malformed;
  std::array<uint8_t, screen_configuration_protocol::MAX_DOCUMENT_BYTES>
      document{};
  bool acknowledgementReady = false;
  uint32_t acknowledgementRequestID = 0;
  screen_configuration::CommitResult acknowledgementResult =
      screen_configuration::CommitResult::Malformed;
  bool activationRequested = false;
  screen_configuration_protocol::ActivationRequest activation{};
  bool activationRejectionReady = false;
  uint32_t activationRejectedRequestID = 0;
  screen_configuration_protocol::ScreenActivationResult
      activationRejectedResult =
          screen_configuration_protocol::ScreenActivationResult::Malformed;
};

struct OutgoingScreenConfigurationSnapshot {
  bool active = false;
  uint32_t requestID = 0;
  uint32_t revision = 0;
  std::size_t documentLength = 0;
  std::size_t chunkPayloadBytes = 0;
  uint8_t chunkCount = 0;
  uint8_t nextChunk = 0;
  std::array<uint8_t, screen_configuration_protocol::MAX_DOCUMENT_BYTES>
      document{};
};

static StaticSemaphore_t screenConfigurationMutexStorage;
static SemaphoreHandle_t screenConfigurationMutex = nullptr;
static BICINO_TASK_DATA screen_configuration_protocol::UploadReassembler
    screenConfigurationUpload;
static BICINO_TASK_DATA StartupConstructed<PendingScreenConfigurationControl>
    pendingScreenConfigurationStorage;
static PendingScreenConfigurationControl &pendingScreenConfiguration =
    pendingScreenConfigurationStorage.value;
static BICINO_TASK_DATA OutgoingScreenConfigurationSnapshot outgoingScreenConfiguration;
static std::atomic<bool> screenConfigurationSnapshotActive{false};
static std::atomic<bool> screenConfigurationResetRequested{false};
static bool screenConfigurationAckPending = false;
static uint32_t screenConfigurationAckRequestID = 0;
static screen_configuration::CommitOutcome screenConfigurationAckOutcome{};
static bool screenActivationResultPending = false;
static std::array<uint8_t, screen_configuration_protocol::ACTIVATION_RESULT_BYTES>
    screenActivationResultFrame{};
static NimBLECharacteristic *screenConfigurationCharacteristic = nullptr;
static BICINO_TASK_DATA std::array<uint8_t,
                  screen_configuration_protocol::MAX_DOCUMENT_BYTES>
    processingScreenConfigurationDocument{};

static bool notifyAuthenticatedNavigation(
    NimBLECharacteristic *characteristic, const uint8_t *data, size_t length,
    NotificationKind kind = NotificationKind::Control, Recipient target = {});
static void processDeferredNotifications();
static void scheduleDeferredNotificationEvent();
static void deferredNotificationEventHandler(struct ble_npl_event *event);
static void pumpPendingMapTransferStatusChunks();
static void pumpPendingDeviceTransferStatusChunks();
static void resetPendingDeviceTransferStatusChunks();
static void queueTransferControl(ble_transfer::Action action,
                                 uint8_t notifications);
static void pumpPendingRendererDiagnosticsChunks();

static void clearRendererWindowRequest() {
  portENTER_CRITICAL(&rendererWindowRequestMux);
  pendingRendererWindowRequest = {};
  rendererWindowRequestPending = false;
  portEXIT_CRITICAL(&rendererWindowRequestMux);
}

static void queueRendererWindowRequest(
    const renderer_diagnostics_ble_protocol::WindowRequest &request) {
  portENTER_CRITICAL(&rendererWindowRequestMux);
  pendingRendererWindowRequest = request;
  rendererWindowRequestPending = true;
  portEXIT_CRITICAL(&rendererWindowRequestMux);
  ui_scheduler::notify(ui_scheduler::WakeReason::Ble);
}

#if BLE_RADIO_CHARACTERIZATION
static const char *advertisingModeName(
    ble_radio_policy::AdvertisingMode mode) {
  switch (mode) {
  case ble_radio_policy::AdvertisingMode::Fast:
    return "fast";
  case ble_radio_policy::AdvertisingMode::Slow:
    return "slow";
  case ble_radio_policy::AdvertisingMode::Default:
  default:
    return "default";
  }
}

static const char *connectionProfileName(
    ble_radio_policy::ConnectionProfile profile) {
  switch (profile) {
  case ble_radio_policy::ConnectionProfile::Navigation:
    return "navigation";
  case ble_radio_policy::ConnectionProfile::Idle:
    return "idle";
  case ble_radio_policy::ConnectionProfile::Transfer:
    return "transfer";
  case ble_radio_policy::ConnectionProfile::Unset:
  default:
    return "unset";
  }
}
#endif

static esp_power_level_t configuredTxPowerLevel() {
  switch (ble_radio_policy::kConfiguration.txPowerDbm) {
  case 0:
    return ESP_PWR_LVL_N0;
  case 3:
    return ESP_PWR_LVL_P3;
  case 9:
  default:
    return ESP_PWR_LVL_P9;
  }
}

static void recordConnectionParameters(const ble_gap_conn_desc &description,
                                       uint32_t nowMs) {
  withLinkRegistry(portMAX_DELAY, [&](Registry &r) {
    r.update(r.find(description.conn_handle), [&](Link &s) {
      s.interval = description.conn_itvl;
      s.latency = description.conn_latency;
      s.supervisionTimeout = description.supervision_timeout;
    });
  });
  const auto owner = ownerLink();
  if (owner.connected && owner.handle != description.conn_handle) return;
  portENTER_CRITICAL(&radioDebugMux);
  const bool changed = !radioDebugSnapshot.connectionParametersValid ||
                       radioDebugSnapshot.connectionIntervalUnits !=
                           description.conn_itvl ||
                       radioDebugSnapshot.connectionLatency !=
                           description.conn_latency ||
                       radioDebugSnapshot.supervisionTimeoutUnits !=
                           description.supervision_timeout;
  radioDebugSnapshot.connectionParametersValid = true;
  radioDebugSnapshot.connectionIntervalUnits = description.conn_itvl;
  radioDebugSnapshot.connectionLatency = description.conn_latency;
  radioDebugSnapshot.supervisionTimeoutUnits = description.supervision_timeout;
  radioDebugSnapshot.connectionParameterSampleCount++;
  radioDebugSnapshot.lastConnectionParameterSampleMs = nowMs;
  portEXIT_CRITICAL(&radioDebugMux);
  lastConnectionParameterSampleMs.store(nowMs, std::memory_order_release);
#if FIRMWARE_DIAGNOSTICS || POWER_METRICS
  if (changed) {
    Serial.printf(
        "BLE Radio: effective intervalUnits=%u latency=%u timeoutUnits=%u\n",
        description.conn_itvl, description.conn_latency,
        description.supervision_timeout);
  }
#else
  (void)changed;
#endif
}

#if BLE_RADIO_CHARACTERIZATION
static void applyCharacterizationAdvertisingMode(
    ble_radio_policy::AdvertisingMode mode, bool restartAdvertising) {
  NimBLEAdvertising *advertising = NimBLEDevice::getAdvertising();
  if (advertising == nullptr) {
    return;
  }
  if (restartAdvertising) {
    if (!advertising->isAdvertising() ||
        !NimBLEDevice::stopAdvertising()) {
      return;
    }
  }
  const ble_radio_policy::IntervalRange &range =
      mode == ble_radio_policy::AdvertisingMode::Slow
          ? ble_radio_policy::kConfiguration.slowAdvertising
          : ble_radio_policy::kConfiguration.fastAdvertising;
  advertising->setMinInterval(range.minimumUnits);
  advertising->setMaxInterval(range.maximumUnits);
  const uint32_t nowMs = millis();
  radioAdvertisingMode.store(static_cast<uint8_t>(mode),
                             std::memory_order_release);
  radioAdvertisingModeStartedMs.store(nowMs, std::memory_order_release);
  portENTER_CRITICAL(&radioDebugMux);
  radioDebugSnapshot.advertisingMode = mode;
  portEXIT_CRITICAL(&radioDebugMux);
  Serial.printf("BLE Radio: advertising mode=%s minUnits=%u maxUnits=%u\n",
                advertisingModeName(mode), range.minimumUnits,
                range.maximumUnits);
  if (restartAdvertising &&
      representativeLink().handle ==
          BLE_HS_CONN_HANDLE_NONE &&
      !NimBLEDevice::startAdvertising()) {
    Serial.println("BLE Radio: failed to restart advertising");
  }
}

static void processRadioCharacterization(uint32_t nowMs,
                                         NimBLEServer *server) {
  const uint16_t connectionHandle =
      representativeLink().handle;
  if (connectionHandle == BLE_HS_CONN_HANDLE_NONE) {
    const bool wakeRequested =
        radioUserWakePending.exchange(false, std::memory_order_acq_rel);
    const auto currentMode = static_cast<ble_radio_policy::AdvertisingMode>(
        radioAdvertisingMode.load(std::memory_order_acquire));
    const uint32_t modeStartedMs =
        radioAdvertisingModeStartedMs.load(std::memory_order_acquire);
    const auto desiredMode = ble_radio_policy::nextAdvertisingMode(
        currentMode, nowMs - modeStartedMs, wakeRequested);
    if (desiredMode != currentMode || wakeRequested) {
      applyCharacterizationAdvertisingMode(desiredMode, true);
    }
    return;
  }

  radioUserWakePending.store(false, std::memory_order_release);
  const auto desiredProfile = ble_radio_policy::connectionProfile(
      radioNavigationActive.load(std::memory_order_acquire));
  const auto appliedProfile =
      static_cast<ble_radio_policy::ConnectionProfile>(
          radioRequestedConnectionProfile.load(std::memory_order_acquire));
  if (server != nullptr && desiredProfile != appliedProfile) {
    const ble_radio_policy::ConnectionParameters &parameters =
        ble_radio_policy::connectionParameters(desiredProfile);
    server->updateConnParams(
        connectionHandle, parameters.minimumIntervalUnits,
        parameters.maximumIntervalUnits, parameters.latency,
        parameters.supervisionTimeoutUnits);
    radioRequestedConnectionProfile.store(
        static_cast<uint8_t>(desiredProfile), std::memory_order_release);
    portENTER_CRITICAL(&radioDebugMux);
    radioDebugSnapshot.requestedConnectionProfile = desiredProfile;
    portEXIT_CRITICAL(&radioDebugMux);
    Serial.printf(
        "BLE Radio: requested profile=%s intervalUnits=%u-%u latency=%u "
        "timeoutUnits=%u\n",
        connectionProfileName(desiredProfile),
        parameters.minimumIntervalUnits, parameters.maximumIntervalUnits,
        parameters.latency, parameters.supervisionTimeoutUnits);
  }
}
#endif

static void queueOwnershipUiUpdate() {
  if (!deviceOwnershipReady || deviceOwnershipMutex == nullptr ||
      xSemaphoreTake(deviceOwnershipMutex, pdMS_TO_TICKS(100)) != pdTRUE) {
    return;
  }
  const bool claimed = deviceOwnership.isClaimed();
  const bool pairingActive = deviceOwnership.hasPairingCode();
  const bool pairingConfirmed =
      deviceOwnership.isPairingConfirmedOnDevice();
  const uint32_t pairingCode =
      pairingActive ? deviceOwnership.pairingCode() : 0;
  const uint32_t pairingGeneration =
      pairingActive ? deviceOwnership.pairingGeneration() : 0;
  xSemaphoreGive(deviceOwnershipMutex);
  portENTER_CRITICAL(&ownershipUiMux);
  ownershipUiClaimed = claimed;
  ownershipUiConnected = bleNavServer.isConnected();
  ownershipUiAuthenticated = bleSessionAuthenticated;
  ownershipUiPairingActive = pairingActive;
  ownershipUiPairingConfirmedOnDevice = pairingConfirmed;
  ownershipUiPairingCode = pairingCode;
  ownershipUiPairingGeneration = pairingGeneration;
  ownershipUiUpdatePending = true;
  portEXIT_CRITICAL(&ownershipUiMux);
  ui_scheduler::notify(ui_scheduler::WakeReason::Ble);
}

static void applyPendingOwnershipUiUpdate() {
  pre_connection_presentation::Snapshot snapshot;
  uint32_t pairingGeneration = 0;
  portENTER_CRITICAL(&ownershipUiMux);
  const bool pending = ownershipUiUpdatePending;
  if (pending) {
    snapshot.claimed = ownershipUiClaimed;
    snapshot.connected = ownershipUiConnected;
    snapshot.authenticated = ownershipUiAuthenticated;
    snapshot.pairingActive = ownershipUiPairingActive;
    snapshot.pairingConfirmedOnDevice =
        ownershipUiPairingConfirmedOnDevice;
    snapshot.pairingCode = ownershipUiPairingCode;
    pairingGeneration = ownershipUiPairingGeneration;
    ownershipUiUpdatePending = false;
  }
  portEXIT_CRITICAL(&ownershipUiMux);
  if (pending) {
    pre_connection_presentation::presentThenUpdateComparisonGate(
        snapshot, pairingGeneration,
        [](const pre_connection_presentation::Snapshot &nextSnapshot,
           pre_connection_presentation::Phase) {
          updateWaitingOwnershipStatus(nextSnapshot);
        },
        [](uint32_t generation) {
          portENTER_CRITICAL(&ownershipUiMux);
          ownershipComparisonRenderGate.request(generation);
#ifdef WAVESHARE_EPAPER_397
          epaper::setPairingGeneration(generation);
#endif
          portEXIT_CRITICAL(&ownershipUiMux);
        },
        [] {
          portENTER_CRITICAL(&ownershipUiMux);
          ownershipComparisonRenderGate.cancel();
#ifdef WAVESHARE_EPAPER_397
          epaper::setPairingGeneration(0);
#endif
          portEXIT_CRITICAL(&ownershipUiMux);
        });
  }
}

static void applyOwnershipAdvertisingData() {
  if (!deviceOwnershipReady || deviceOwnershipMutex == nullptr ||
      xSemaphoreTake(deviceOwnershipMutex, pdMS_TO_TICKS(100)) != pdTRUE) {
    return;
  }
  const std::string name = deviceOwnership.advertisedName();
  const std::vector<uint8_t> manufacturerData =
      deviceOwnership.advertisementManufacturerData();
  xSemaphoreGive(deviceOwnershipMutex);
  NimBLEDevice::setDeviceName(name);
  NimBLEAdvertising *advertising = NimBLEDevice::getAdvertising();
  advertising->setName(name);
  advertising->setManufacturerData(manufacturerData);
  ownershipAdvertisingDirty = false;
}

NavigationData getCurrentNavigationData() { return currentNavData.read(); }

bool hasCurrentNavigationData() {
  const auto data = currentNavData.read();
  return data.distance > 0 || data.action[0] != '\0' || data.street[0] != '\0';
}

// UI task only: written by handleGpsPayload(), read by the Ride Stats
// presenter. The session generation is the atomic ride payload generation.
static phone_ride_totals::Stamp phoneRideTotalsStamp;
// Host task: when the connected controller's ride lease was last confirmed
// (a LEASE_OK answer to its claim or heartbeat); zero for never.
static std::atomic<uint32_t> rideLeaseRenewedAtMs{0};

bool phoneRideTotalsFresh(uint32_t nowMs) {
  return phone_ride_totals::fresh(
      phoneRideTotalsStamp, nowMs,
      ridePayloadGeneration.load(std::memory_order_acquire),
      rideLeaseRenewedAtMs.load(std::memory_order_acquire));
}

int16_t getPhoneBatteryLevelPercent() { return phoneBatteryLevelPercent; }
bool isPhoneBatteryCharging() { return phoneBatteryCharging; }
int32_t getLocalTimeSetting() { return localTimeSetting; }

DestinationCatalogSnapshot getDestinationCatalogSnapshot() {
  portENTER_CRITICAL(&destinationPickerMux);
  DestinationCatalogSnapshot snapshot = destinationCatalog;
  portEXIT_CRITICAL(&destinationPickerMux);
  return snapshot;
}

DestinationPickerStatusSnapshot getDestinationPickerStatusSnapshot() {
  portENTER_CRITICAL(&destinationPickerMux);
  DestinationPickerStatusSnapshot snapshot = destinationPickerStatus;
  portEXIT_CRITICAL(&destinationPickerMux);
  return snapshot;
}

static void setDestinationPickerStatus(DestinationPickerStatusCode code,
                                       uint32_t generation, uint16_t token,
                                       i18n::Text message) {
  const uint32_t nowMs = millis();
  portENTER_CRITICAL(&destinationPickerMux);
  destinationPickerStatus.code = code;
  destinationPickerStatus.generation = generation;
  destinationPickerStatus.token = token;
  destinationPickerStatus.revision++;
  destinationPickerStatus.message = message;
  destinationStatusUpdatedMs = nowMs;
  portEXIT_CRITICAL(&destinationPickerMux);
  ui_scheduler::notify(ui_scheduler::WakeReason::Ble);
}

static bool beginDestinationRequest(uint32_t nowMs) {
  portENTER_CRITICAL(&destinationPickerMux);
  if (destinationRequestPending) {
    portEXIT_CRITICAL(&destinationPickerMux);
    return false;
  }
  destinationRequestPending = true;
  destinationRequestStartedMs = nowMs;
  portEXIT_CRITICAL(&destinationPickerMux);
  return true;
}

static bool applyDestinationResponseIfPending(
    DestinationPickerStatusCode code, uint32_t generation, uint16_t token,
    i18n::Text message) {
  const uint32_t nowMs = millis();
  portENTER_CRITICAL(&destinationPickerMux);
  const bool matches = destinationRequestPending &&
                       destinationPickerStatus.generation == generation &&
                       destinationPickerStatus.token == token;
  if (matches) {
    destinationPickerStatus.code = code;
    destinationPickerStatus.revision++;
    destinationPickerStatus.message = message;
    destinationStatusUpdatedMs = nowMs;
    if (code != DestinationPickerStatusCode::Calculating) {
      destinationRequestPending = false;
    }
  }
  portEXIT_CRITICAL(&destinationPickerMux);
  if (matches) {
    ui_scheduler::notify(ui_scheduler::WakeReason::Ble);
  }
  return matches;
}

static bool finishDestinationRequestIfPending() {
  portENTER_CRITICAL(&destinationPickerMux);
  const bool wasPending = destinationRequestPending;
  destinationRequestPending = false;
  portEXIT_CRITICAL(&destinationPickerMux);
  return wasPending;
}

static bool destinationRequestTimedOut(uint32_t nowMs) {
  portENTER_CRITICAL(&destinationPickerMux);
  const bool timedOut = destinationRequestPending &&
                        static_cast<uint32_t>(nowMs -
                                              destinationRequestStartedMs) >
                            destination_picker_protocol::REQUEST_TIMEOUT_MS;
  if (timedOut) {
    destinationRequestPending = false;
  }
  portEXIT_CRITICAL(&destinationPickerMux);
  return timedOut;
}

static bool destinationStatusShouldExpire(uint32_t nowMs) {
  portENTER_CRITICAL(&destinationPickerMux);
  const bool shouldExpire =
      !destinationRequestPending &&
      destinationPickerStatus.code != DestinationPickerStatusCode::Idle &&
      static_cast<uint32_t>(nowMs - destinationStatusUpdatedMs) >
          destination_picker_protocol::TERMINAL_STATUS_DISPLAY_MS;
  portEXIT_CRITICAL(&destinationPickerMux);
  return shouldExpire;
}

static bool destinationCatalogContains(uint32_t generation, uint16_t token) {
  bool found = false;
  portENTER_CRITICAL(&destinationPickerMux);
  if (destinationCatalog.generation == generation) {
    for (uint8_t i = 0; i < destinationCatalog.count; i++) {
      if (destinationCatalog.items[i].token == token) {
        found = true;
        break;
      }
    }
  }
  portEXIT_CRITICAL(&destinationPickerMux);
  return found;
}

static scoped_watch_payload_policy::RequestSessionRole
currentRequestSessionRole() {
  if (!deviceOwnershipReady || deviceOwnershipMutex == nullptr ||
      xSemaphoreTake(deviceOwnershipMutex, pdMS_TO_TICKS(100)) != pdTRUE) {
    // Owner-only requests fail closed when role state cannot be read.
    return scoped_watch_payload_policy::RequestSessionRole::Unreadable;
  }
  const bool scopedWatch = deviceOwnership.watchLeads(millis()) ||
                           !deviceOwnership.authenticatedOwnerSessionId();
  xSemaphoreGive(deviceOwnershipMutex);
  return scopedWatch
             ? scoped_watch_payload_policy::RequestSessionRole::ScopedWatch
             : scoped_watch_payload_policy::RequestSessionRole::Owner;
}

bool requestDestinationRoute(uint32_t generation, uint16_t token) {
  if (!destinationCatalogContains(generation, token)) {
    setDestinationPickerStatus(DestinationPickerStatusCode::Stale, generation,
                               token, i18n::Text::NavigationDestinationListChanged);
    return false;
  }
  if (!bleNavServer.isConnected() || !bleSessionAuthenticated ||
      mapTransferStatusCharacteristic == nullptr) {
    setDestinationPickerStatus(DestinationPickerStatusCode::Failed, generation,
                               token, i18n::Text::NavigationOpenApp);
    return false;
  }
  if (currentRequestSessionRole() !=
      scoped_watch_payload_policy::RequestSessionRole::Owner) {
    setDestinationPickerStatus(DestinationPickerStatusCode::Failed, generation,
                               token, i18n::Text::NavigationOpenIphone);
    return false;
  }
  if (!beginDestinationRequest(millis())) {
    return false;
  }

  uint8_t request[10] = {'D', 'R', 'E', 'Q'};
  destination_picker_protocol::writeUInt32LE(generation, request + 4);
  destination_picker_protocol::writeUInt16LE(token, request + 8);
  setDestinationPickerStatus(DestinationPickerStatusCode::Calculating,
                             generation, token, i18n::Text::NavigationStarting);
  if (!notifyAuthenticatedNavigation(mapTransferStatusCharacteristic, request,
                                     sizeof(request))) {
    finishDestinationRequestIfPending();
    setDestinationPickerStatus(DestinationPickerStatusCode::Failed, generation,
                               token, i18n::Text::NavigationNotificationFailed);
    return false;
  }
  Serial.printf("BLE Destination: requested generation=%lu token=%u\n",
                (unsigned long)generation, token);
  return true;
}

bool BLENavigationServer::canRequestWorkoutStart() const {
  return workoutStartRequestPresentation() ==
         WorkoutStartRequestPresentation::StartOnIPhone;
}

WorkoutStartRequestPresentation
BLENavigationServer::workoutStartRequestPresentation() const {
  using PolicyPresentation =
      scoped_watch_payload_policy::OwnerOnlyRequestPresentation;
  switch (scoped_watch_payload_policy::ownerOnlyRequestPresentation(
      connected.load(), bleSessionAuthenticated.load(),
      mapTransferStatusCharacteristic != nullptr,
      currentRequestSessionRole())) {
  case PolicyPresentation::OwnerAction:
    return WorkoutStartRequestPresentation::StartOnIPhone;
  case PolicyPresentation::ScopedWatchAction:
    return WorkoutStartRequestPresentation::StartOnAppleWatch;
  case PolicyPresentation::Unavailable:
    return WorkoutStartRequestPresentation::Unavailable;
  }
  return WorkoutStartRequestPresentation::Unavailable;
}

bool BLENavigationServer::requestWorkoutStart() {
  if (!canRequestWorkoutStart()) {
    Serial.println("BLE Workout: open the authenticated app to start");
    return false;
  }

  static constexpr uint8_t request[] = {'W', 'R', 'E', 'Q'};
  if (!notifyAuthenticatedNavigation(mapTransferStatusCharacteristic, request,
                                     sizeof(request))) {
    Serial.println("BLE Workout: secure start request failed");
    return false;
  }
  Serial.println("BLE Workout: start requested from Ride Stats");
  return true;
}

static uint8_t deviceScreenBit(uint8_t screen) {
  // Nearby is the highest raw screen type; Elevation precedes it.
  static_assert(DEVICE_SCREEN_NEARBY > DEVICE_SCREEN_ELEVATION &&
                DEVICE_SCREEN_NEARBY < 8, "screen bits must fit one byte");
  return (screen <= DEVICE_SCREEN_NEARBY) ? (1 << screen) : 0;
}

static uint8_t normalizedEnabledScreensMask(int32_t rawMask) {
  uint8_t mask = (uint8_t)rawMask & DEVICE_SCREEN_SUPPORTED_MASK;
  return mask == 0 ? DEVICE_SCREEN_DEFAULT_MASK : mask;
}

static uint8_t normalizedDefaultScreen(int32_t rawDefault,
                                       uint8_t enabledScreensMask) {
  uint8_t defaultScreen =
      rawDefault >= 0 && rawDefault <= DEVICE_SCREEN_NEARBY
          ? (uint8_t)rawDefault
          : (uint8_t)DEVICE_SCREEN_MAP_PLUS_NAVIGATION;
  if (enabledScreensMask & deviceScreenBit(defaultScreen)) {
    return defaultScreen;
  }
  if (enabledScreensMask & deviceScreenBit(DEVICE_SCREEN_MAP_PLUS_NAVIGATION)) {
    return DEVICE_SCREEN_MAP_PLUS_NAVIGATION;
  }
  if (enabledScreensMask & deviceScreenBit(DEVICE_SCREEN_RIDE_STATS)) {
    return DEVICE_SCREEN_RIDE_STATS;
  }
  if (enabledScreensMask & deviceScreenBit(DEVICE_SCREEN_MAP)) {
    return DEVICE_SCREEN_MAP;
  }
  if (enabledScreensMask & deviceScreenBit(DEVICE_SCREEN_NAVIGATION)) {
    return DEVICE_SCREEN_NAVIGATION;
  }
  if (enabledScreensMask & deviceScreenBit(DEVICE_SCREEN_NEARBY)) {
    return DEVICE_SCREEN_NEARBY;
  }
  if (enabledScreensMask & deviceScreenBit(DEVICE_SCREEN_WORLD_RADIO)) {
    return DEVICE_SCREEN_WORLD_RADIO;
  }
  if (enabledScreensMask & deviceScreenBit(DEVICE_SCREEN_ELEVATION)) {
    return DEVICE_SCREEN_ELEVATION;
  }
  if (enabledScreensMask & deviceScreenBit(DEVICE_SCREEN_BATTERY_STATUS)) {
    return DEVICE_SCREEN_BATTERY_STATUS;
  }
  return DEVICE_SCREEN_MAP_PLUS_NAVIGATION;
}

static void clearCurrentNavigationData() {
  currentNavData.publish({0, 0, ""});
  bleDebugStats.updateWith([](BLEDebugStats &stats) {
    stats.currentManeuver = false;
  });
  ui_scheduler::notify(ui_scheduler::WakeReason::Ble);
}

// Route geometry debouncing - skip redundant parses
static uint32_t lastRouteHash = 0;
static size_t lastRouteLen = 0;
enum class PendingMapInputType : uint8_t { Route, Gps, Setting };
static constexpr size_t MAX_PENDING_MAP_INPUT_BYTES = 512;
struct PendingMapInput {
  Recipient source{};
  PendingMapInputType type = PendingMapInputType::Route;
  uint16_t length = 0;
  bool fallback = false;
  bool pending = false;
  uint32_t payloadGeneration = 0;
  uint8_t *data = nullptr;
  gps_input_freshness::ArrivalBatch gpsArrivals{};
#if FIRMWARE_DIAGNOSTICS && defined(DEVICE_REMOTE_DEBUG) && DEVICE_REMOTE_DEBUG
  uint32_t timingSession = 0;
  uint32_t timingOrdinal = 0;
  uint32_t admittedAtUs = 0;
#endif
};
struct PendingRouteRideDelivery {
  bool pending = false;
  ride_delivery_protocol::CommandType type =
      ride_delivery_protocol::CommandType::NavigationClear;
  uint8_t memberIndex = 0;
  uint8_t memberCount = 0;
  ride_delivery_protocol::CommandId commandId{};
  uint32_t stateGeneration = 0;
  uint32_t leaseGeneration = 0;
  ride_delivery_protocol::Result result =
      ride_delivery_protocol::Result::Success;

  bool sameIdentity(const PendingRouteRideDelivery &other) const {
    return pending && other.pending && type == other.type &&
           commandId == other.commandId &&
           stateGeneration == other.stateGeneration &&
           leaseGeneration == other.leaseGeneration;
  }

  ride_delivery_protocol::CommandMember member() const {
    ride_delivery_protocol::CommandMember value{};
    value.type = type;
    value.memberIndex = memberIndex;
    value.memberCount = memberCount;
    value.commandId = commandId;
    value.stateGeneration = stateGeneration;
    return value;
  }
};
static StaticSemaphore_t pendingMapInputMutexStorage;
static SemaphoreHandle_t pendingMapInputMutex = nullptr;
static PendingMapInput pendingRouteInput;
static PendingRouteRideDelivery pendingRouteRideDelivery;
static PendingMapInput pendingGpsInput;
static constexpr size_t MAP_SETTING_SLOT_COUNT = 256;
static constexpr size_t MAP_SETTING_MASK_BYTES = MAP_SETTING_SLOT_COUNT / 8;
// The 256-way table keeps independently queued setting IDs from replacing one
// another, but its entries contain only mailbox metadata and payload pointers.
// Keep the actual setting payloads in their existing bounded allocations while
// placing this non-secret, long-lived table in PSRAM so TLS retains contiguous
// internal headroom during remote-debug frame responses.
static PendingMapInput *pendingSettingInputs = nullptr;
static uint8_t pendingSettingMask[MAP_SETTING_MASK_BYTES] = {0};
static std::atomic<uint16_t> pendingMapInputCount{0};

static bool ensurePendingSettingInputs() {
  if (pendingSettingInputs != nullptr)
    return true;
  void *storage = heap_caps_malloc(
      sizeof(PendingMapInput) * MAP_SETTING_SLOT_COUNT,
      MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT);
  if (storage == nullptr)
    return false;
  auto *inputs = static_cast<PendingMapInput *>(storage);
  for (size_t index = 0; index < MAP_SETTING_SLOT_COUNT; ++index)
    new (&inputs[index]) PendingMapInput();
  pendingSettingInputs = inputs;
  return true;
}

static void noteRideDeliveryMember(
    const ride_delivery_protocol::CommandMember &member,
    ride_delivery_protocol::Result result,
    uint32_t expectedLeaseGeneration = 0);
static uint32_t currentAuthoritativeRideLeaseGeneration(
    TickType_t waitTicks = pdMS_TO_TICKS(100));

static bool pendingRouteDeliveryMatchesCurrentLease(
    const PendingRouteRideDelivery &delivery) {
  return delivery.pending && ride_delivery_protocol::leaseMatches(
                                 delivery.leaseGeneration,
                                 currentAuthoritativeRideLeaseGeneration());
}

static void resetRideDeliveryTracking() {
  portENTER_CRITICAL(&rideDeliveryTrackerMux);
  rideDeliveryTracker.reset();
  portEXIT_CRITICAL(&rideDeliveryTrackerMux);
  if (pendingMapInputMutex != nullptr &&
      xSemaphoreTake(pendingMapInputMutex, portMAX_DELAY) == pdTRUE) {
    auto clearInput = [](PendingMapInput &input) {
      free(input.data);
      input = {};
    };
    const unsigned removed = pendingRouteInput.pending + pendingGpsInput.pending;
    clearInput(pendingRouteInput);
    clearInput(pendingGpsInput);
    // Settings belong to the owner session, independently of the writer.
    if (removed) pendingMapInputCount.fetch_sub(removed, std::memory_order_acq_rel);
    pendingRouteRideDelivery = {};
    xSemaphoreGive(pendingMapInputMutex);
  }
}

// Advances the ride payload generation for mailbox/command fencing and clears
// transient GPS freshness without erasing same-session navigation or workout
// retention (a same-session owner lease reclaim after >= 15 s must keep them).
static void advanceRidePayloadGeneration() {
  bleDebugStats.updateWith([](BLEDebugStats &stats) { stats.gpsSource = {}; });
  uint32_t next = ridePayloadGeneration.fetch_add(
      1, std::memory_order_acq_rel) + 1U;
  if (next == 0) {
    ridePayloadGeneration.store(1, std::memory_order_release);
  }
}

// Session or explicit controller-release boundary: clears retained route,
// maneuver, and workout activity in addition to advancing the generation.
static void resetRideSessionGeneration() {
  bleDebugStats.updateWith(
      [](BLEDebugStats &stats) { stats.clearRideActivity(); });
  advanceRidePayloadGeneration();
}

// Native route/GPS timing only; ordinary/production builds optimize this away.
// Declared before ScopedNimbleCallback at callsites so its MTU query and teardown
// remain inside callbackUs. No allocation, logging, or payload capture here.
class DeliveryCallbackScope {
public:
#if FIRMWARE_DIAGNOSTICS && defined(DEVICE_REMOTE_DEBUG) && DEVICE_REMOTE_DEBUG
  explicit DeliveryCallbackScope(uint8_t channel)
      : startedUs_(micros()), phaseUs_(startedUs_),
        value_(renderer_diagnostics::beginDeliveryCallback(channel, millis())) {}
  ~DeliveryCallbackScope() {
    if (!authFinished_) authenticated(false);
    value_.callbackUs = micros() - startedUs_;
    renderer_diagnostics::completeDeliveryCallback(value_);
  }
  void setupComplete() {
    const uint32_t now = micros();
    value_.setupUs = now - startedUs_;
    phaseUs_ = now;
    progress(renderer_diagnostics::DeliveryCallbackPhase::Authenticating);
  }
  void authenticated(bool accepted) {
    value_.authenticationUs = micros() - phaseUs_;
    value_.authenticated = accepted;
    authFinished_ = true;
    progress(renderer_diagnostics::DeliveryCallbackPhase::AuthenticationFinished);
  }
  void beginMailbox() {
    phaseUs_ = micros();
    progress(renderer_diagnostics::DeliveryCallbackPhase::Allocating);
  }
  void allocated() {
    const uint32_t now = micros();
    value_.allocationUs = now - phaseUs_;
    phaseUs_ = now;
    progress(renderer_diagnostics::DeliveryCallbackPhase::WaitingForMailbox);
  }
  void locked() {
    const uint32_t now = micros();
    value_.mailboxWaitUs = now - phaseUs_;
    phaseUs_ = now;
    progress(renderer_diagnostics::DeliveryCallbackPhase::HoldingMailbox);
  }
  void released() {
    value_.mailboxHoldUs = micros() - phaseUs_;
    value_.mailboxAccepted = true;
    progress(renderer_diagnostics::DeliveryCallbackPhase::Dispatching);
  }
  uint32_t session() const { return value_.session; }
  uint32_t ordinal() const { return value_.ordinal; }
private:
  void progress(renderer_diagnostics::DeliveryCallbackPhase phase) {
    renderer_diagnostics::noteDeliveryCallbackProgress(value_, phase, millis());
  }
  uint32_t startedUs_;
  uint32_t phaseUs_;
  renderer_diagnostics::DeliveryCallbackTiming value_;
  bool authFinished_ = false;
#else
  explicit DeliveryCallbackScope(uint8_t) {}
  void setupComplete() {}
  void authenticated(bool) {}
  void beginMailbox() {}
  void allocated() {}
  void locked() {}
  void released() {}
#endif
};

static bool queueMapInput(Recipient sender, PendingMapInputType type, const uint8_t *data,
                          size_t len, const char *source,
                          const ride_delivery_protocol::CommandMember
                              *rideDeliveryMember = nullptr,
                          uint32_t rideDeliveryLeaseGeneration = 0,
                          ride_delivery_protocol::Result rideDeliveryResult =
                              ride_delivery_protocol::Result::Success,
                          DeliveryCallbackScope *timing = nullptr) {
  if (timing != nullptr) timing->beginMailbox();
  if (pendingMapInputMutex == nullptr || len > MAX_PENDING_MAP_INPUT_BYTES ||
      (len > 0 && data == nullptr)) {
    Serial.printf("BLE: rejected queued map input type=%u len=%u\n",
                  static_cast<unsigned>(type), static_cast<unsigned>(len));
    return false;
  }
  uint32_t gpsReceivedAtMs = 0;
  if (type == PendingMapInputType::Gps) {
    power_metrics::noteBlePacket(power_metrics::BlePacketClass::Gps);
    if (!gps_input_freshness::acceptsPayload(data, len)) {
      Serial.printf("BLE: Rejected malformed %s GPS position (%u bytes)\n",
                    source == nullptr ? "unknown" : source,
                    static_cast<unsigned>(len));
      return false;
    }
    // Capture transport freshness on the authenticated NimBLE callback task,
    // before allocation or a potentially delayed UI-task mailbox drain.
    gpsReceivedAtMs = millis();
  }
  PendingMapInput input;
  input.type = type;
  input.source = sender;
  input.length = static_cast<uint16_t>(len);
  input.fallback = source != nullptr && strcmp(source, "fallback") == 0;
  input.pending = true;
  input.payloadGeneration =
      ridePayloadGeneration.load(std::memory_order_acquire);
  if (len > 0) {
    input.data = static_cast<uint8_t *>(malloc(len));
    if (input.data == nullptr) {
      Serial.printf("BLE: map input allocation failed type=%u len=%u\n",
                    static_cast<unsigned>(type), static_cast<unsigned>(len));
      return false;
    }
    memcpy(input.data, data, len);
  }
  PendingMapInput *slot = nullptr;
  switch (type) {
  case PendingMapInputType::Route:
    slot = &pendingRouteInput;
    break;
  case PendingMapInputType::Gps:
    slot = &pendingGpsInput;
    break;
  case PendingMapInputType::Setting:
    if (len == 0 || pendingSettingInputs == nullptr) {
      if (len == 0) {
        Serial.println("BLE: rejected queued map setting without an ID");
      } else {
        Serial.println(
            "BLE: rejected queued map setting without mailbox storage");
      }
      free(input.data);
      return false;
    }
    slot = &pendingSettingInputs[data[0]];
    break;
  }

  if (timing != nullptr) timing->allocated();
  if (!takeTrackedMutex(pendingMapInputMutex, portMAX_DELAY, "map_input")) {
    free(input.data);
    return false;
  }
  if (timing != nullptr) timing->locked();
  PendingMapInput replaced = *slot;
  PendingRouteRideDelivery replacedRouteDelivery{};
  bool rejectedReplacedRouteDelivery = false;
  if (type == PendingMapInputType::Route) {
    replacedRouteDelivery = pendingRouteRideDelivery;
    pendingRouteRideDelivery = {};
    if (rideDeliveryMember != nullptr) {
      pendingRouteRideDelivery.pending = true;
      pendingRouteRideDelivery.type = rideDeliveryMember->type;
      pendingRouteRideDelivery.memberIndex = rideDeliveryMember->memberIndex;
      pendingRouteRideDelivery.memberCount = rideDeliveryMember->memberCount;
      pendingRouteRideDelivery.commandId = rideDeliveryMember->commandId;
      pendingRouteRideDelivery.stateGeneration =
          rideDeliveryMember->stateGeneration;
      pendingRouteRideDelivery.leaseGeneration =
          rideDeliveryLeaseGeneration;
      pendingRouteRideDelivery.result = rideDeliveryResult;
    }
    rejectedReplacedRouteDelivery = replacedRouteDelivery.pending &&
        !replacedRouteDelivery.sameIdentity(pendingRouteRideDelivery);
  }
  if (type == PendingMapInputType::Gps) {
    input.gpsArrivals = replaced.gpsArrivals;
    input.gpsArrivals.observe(gpsReceivedAtMs);
  }
#if FIRMWARE_DIAGNOSTICS && defined(DEVICE_REMOTE_DEBUG) && DEVICE_REMOTE_DEBUG
  if (timing != nullptr) {
    input.timingSession = timing->session();
    input.timingOrdinal = timing->ordinal();
    input.admittedAtUs = micros();
  }
#endif
  *slot = input;
  if (!replaced.pending) {
    pendingMapInputCount.fetch_add(1, std::memory_order_release);
  }
  if (type == PendingMapInputType::Setting) {
    const uint8_t settingId = data[0];
    pendingSettingMask[settingId / 8] |=
        static_cast<uint8_t>(1U << (settingId % 8));
  }
  xSemaphoreGive(pendingMapInputMutex);
  if (timing != nullptr) timing->released();
  // Latest-state mailboxes make periodic GPS and repeated route/settings
  // updates bounded without ever dropping the newest authoritative value.
  free(replaced.data);
  if (rejectedReplacedRouteDelivery &&
      pendingRouteDeliveryMatchesCurrentLease(replacedRouteDelivery)) {
    noteRideDeliveryMember(
        replacedRouteDelivery.member(),
        ride_delivery_protocol::Result::ResourceRejected,
        replacedRouteDelivery.leaseGeneration);
  }
  ui_scheduler::notify(ui_scheduler::WakeReason::Ble);
  return true;
}
#if defined(WAVESHARE_AMOLED_175) || defined(WAVESHARE_AMOLED_206) || defined(WAVESHARE_EPAPER_397)
static uint32_t lastBleRtcSyncMs = 0;
constexpr uint32_t BLE_RTC_SYNC_INTERVAL_MS = 10UL * 60UL * 1000UL;
#endif

struct BleIdentity {
  uint8_t address[6] = {};
  bool created = false;
};

static void formatBleAddress(const uint8_t *address, char *out,
                             size_t outSize) {
  if (address == nullptr || out == nullptr || outSize == 0) {
    return;
  }

  snprintf(out, outSize, "%02x:%02x:%02x:%02x:%02x:%02x", address[5],
           address[4], address[3], address[2], address[1], address[0]);
}

static bool loadOrCreateStableRandomIdentity(BleIdentity &identity) {
  Preferences prefs;
  if (!prefs.begin("bleIdentity", false)) {
    Serial.println("BLE: Failed to open BLE identity NVS");
    return false;
  }

  if (prefs.isKey("addr") &&
      prefs.getBytesLength("addr") == sizeof(identity.address) &&
      prefs.getBytes("addr", identity.address, sizeof(identity.address)) ==
          sizeof(identity.address)) {
    prefs.end();
    return true;
  }

  uint32_t randomA = esp_random();
  uint32_t randomB = esp_random();
  memcpy(identity.address, &randomA, sizeof(randomA));
  memcpy(identity.address + sizeof(randomA), &randomB, 2);
  identity.address[5] = (identity.address[5] & 0x3F) | 0xC0;
  identity.created = true;

  bool stored =
      prefs.putBytes("addr", identity.address, sizeof(identity.address)) ==
      sizeof(identity.address);
  prefs.end();
  if (!stored) {
    Serial.println("BLE: Failed to persist BLE random static identity");
  }
  return stored;
}

// ---------------------------------------------------------------------------
// Advertising after a NimBLE host reset.
//
// A host reset clears the identity addresses the host holds (pinned
// NimBLE-Arduino 1.4.3: ble_hs_reset() calls ble_hs_id_reset()), and
// resynchronization re-reads only the controller's public address. This
// firmware advertises from the static random identity applied once below, so
// NimBLE-Arduino's own restart after the resync failed with BLE_HS_ENOADDR and
// the phone could not reconnect until a reboot. The host hooks put the
// identity back before the library restarts advertising and leave retained
// evidence of every reset; superviseAdvertising() is the bounded second line
// (ble_advertising_recovery_policy.hpp). Neither explains the reset itself.
// ---------------------------------------------------------------------------
static uint8_t bleRandomIdentityAddress[6] = {};
// Set once on the init task before the host hooks exist; the release/acquire
// pair publishes the address to the host task.
static std::atomic<bool> bleRandomIdentityConfigured{false};
static ble_hs_reset_fn *nimbleLibraryResetCallback = nullptr;
static ble_hs_sync_fn *nimbleLibrarySyncCallback = nullptr;
static std::atomic<bool> bleHostResynced{false};
static ble_npl_event advertisingRecoveryEvent;
static std::atomic<bool> advertisingRecoveryReady{false};
static std::atomic<bool> advertisingRecoveryPosted{false};
static std::atomic<uint16_t> advertisingRecoveryAttempt{0};
// Loop task only.
static ble_advertising_recovery::Supervisor advertisingSupervisor;

static void noteBleRandomIdentity(const uint8_t *address) {
  std::memcpy(bleRandomIdentityAddress, address,
              sizeof(bleRandomIdentityAddress));
  bleRandomIdentityConfigured.store(true, std::memory_order_release);
}

// Host task. NimBLE's status, or zero when the board advertises from its
// public address and there is nothing to restore.
static int restoreBleRandomIdentity() {
  if (!bleRandomIdentityConfigured.load(std::memory_order_acquire))
    return 0;
  return ble_hs_id_set_rnd(bleRandomIdentityAddress);
}

static void recordAdvertisingRecovery(ride_diagnostics::Level level,
                                      const char *event, const char *phase,
                                      uint16_t attempt, int errorCode,
                                      const char *result,
                                      uint32_t durationMs) {
  char fields[160] = {};
  const int written = std::snprintf(
      fields, sizeof(fields),
      "{\"phase\":\"%s\",\"attempt\":%u,\"errorCode\":%d,"
      "\"result\":\"%s\",\"durationMs\":%lu}",
      phase, static_cast<unsigned>(attempt), errorCode, result,
      static_cast<unsigned long>(durationMs));
  if (written > 0 && static_cast<size_t>(written) < sizeof(fields))
    queueProbeRecord(level, "ble", event, fields);
}

// Host task, inside ble_hs_reset(): every link is already gone.
static void onNimbleHostReset(int reason) {
  recordAdvertisingRecovery(ride_diagnostics::Level::Warning, "host_reset",
                            "reset", 0, reason, "none", 0);
  if (nimbleLibraryResetCallback != nullptr)
    nimbleLibraryResetCallback(reason);
}

// Host task, after a successful resynchronization. The library's handler
// restarts advertising with the random address type, so the identity must be
// back first.
static void onNimbleHostSync() {
  HostActivityScope activity("host_sync");
  const int identityResult = restoreBleRandomIdentity();
  if (nimbleLibrarySyncCallback != nullptr)
    nimbleLibrarySyncCallback();
  const bool advertising = ble_gap_adv_active() != 0;
  bleHostResynced.store(true, std::memory_order_release);
  recordAdvertisingRecovery(
      identityResult == 0 && advertising ? ride_diagnostics::Level::Info
                                         : ride_diagnostics::Level::Warning,
      "host_reset", "synced", 0, identityResult,
      advertising ? "advertising" : "not_advertising", 0);
}

// Host task: one supervised attempt, posted by superviseAdvertising().
static void advertisingRecoveryEventHandler(struct ble_npl_event *event) {
  (void)event;
  HostActivityScope activity("advertising_recovery");
  const uint16_t attempt =
      advertisingRecoveryAttempt.load(std::memory_order_acquire);
  // A second central may have arrived between scheduling and dispatch.
  if (desiredAdvertising() == ble_session_policy::Advertising::Off) {
    advertisingRecoveryPosted.store(false, std::memory_order_release);
    return;
  }
  int identityResult = 0;
  bool advertising = ble_gap_adv_active() != 0;
  if (!advertising && ble_hs_synced()) {
    if (!representativeLink().connected) identityResult = restoreBleRandomIdentity();
    refreshLinkAdvertising();
    advertising = ble_gap_adv_active() != 0;
  }
  advertisingRecoveryPosted.store(false, std::memory_order_release);
  // Slow-phase failures are summarized once, not recorded every minute.
  if (advertising || attempt <= ble_advertising_recovery::kFastAttempts) {
    recordAdvertisingRecovery(
        advertising ? ride_diagnostics::Level::Info
                    : ride_diagnostics::Level::Warning,
        "advertising_recovery", "attempt", attempt, identityResult,
        advertising ? "advertising" : "not_advertising", 0);
  }
}

// After NimBLEDevice::init(), which returns only once the host first synced:
// chain the library's own reset/sync handlers behind the identity hooks.
static void installNimbleHostHooks() {
  if (advertisingRecoveryReady.load(std::memory_order_acquire))
    return;
  nimbleLibraryResetCallback = ble_hs_cfg.reset_cb;
  nimbleLibrarySyncCallback = ble_hs_cfg.sync_cb;
  ble_npl_event_init(&advertisingRecoveryEvent,
                     advertisingRecoveryEventHandler, nullptr);
  ble_hs_cfg.reset_cb = onNimbleHostReset;
  ble_hs_cfg.sync_cb = onNimbleHostSync;
  advertisingRecoveryReady.store(true, std::memory_order_release);
}

// Loop task, every pass: notices a synchronized, unconnected host that is not
// advertising and posts bounded restoration attempts to the host task.
static void superviseAdvertising(bool serverConnected) {
  using namespace ble_advertising_recovery;
  if (!advertisingRecoveryReady.load(std::memory_order_acquire))
    return;
  const uint32_t nowMs = millis();
  if (bleHostResynced.exchange(false, std::memory_order_acq_rel))
    advertisingSupervisor.noteHostResynced(nowMs);
  Observation observation;
  observation.nowMs = nowMs;
  // NimBLE documents both reads as single-word and lock-free.
  observation.hostSynced = ble_hs_synced() != 0;
  (void)serverConnected;
  observation.connected = desiredAdvertising() == ble_session_policy::Advertising::Off;
  observation.advertising = ble_gap_adv_active() != 0;
  const Decision decision = advertisingSupervisor.update(observation);
  if (decision.report != Report::None) {
    const bool restored = decision.report == Report::Restored;
    recordAdvertisingRecovery(
        restored ? ride_diagnostics::Level::Info
                 : ride_diagnostics::Level::Warning,
        "advertising_recovery", reportPhase(decision.report),
        decision.attempt, 0, restored ? "advertising" : "not_advertising",
        decision.outageMs);
  }
  if (decision.action != Action::Attempt)
    return;
  bool expected = false;
  if (!advertisingRecoveryPosted.compare_exchange_strong(
          expected, true, std::memory_order_acq_rel,
          std::memory_order_acquire))
    return; // The previous attempt has not run yet.
  advertisingRecoveryAttempt.store(decision.attempt,
                                   std::memory_order_release);
  ble_npl_eventq_put(nimble_port_get_dflt_eventq(),
                     &advertisingRecoveryEvent);
}

static void initBleIdentityAndSecurity(const char *deviceName) {
  char advertisedAddress[18] = "";
#ifdef BLE_DEV_RANDOM_IDENTITY
  NimBLEDevice::setOwnAddrType(BLE_OWN_ADDR_RANDOM, true);
  NimBLEDevice::init(deviceName);
  NimBLEDevice::setCustomGapHandler(bleGapEventListener);
  ble_addr_t randomAddress;
  if (ble_hs_id_gen_rnd(1, &randomAddress) == 0 &&
      ble_hs_id_set_rnd(randomAddress.val) == 0) {
    noteBleRandomIdentity(randomAddress.val);
    formatBleAddress(randomAddress.val, advertisedAddress,
                     sizeof(advertisedAddress));
    Serial.println(
        "BLE: BLE_DEV_RANDOM_IDENTITY enabled; using fresh random identity");
  } else {
    Serial.println("BLE: Failed to configure random identity; using stable "
                   "controller identity");
    NimBLEDevice::setOwnAddrType(BLE_OWN_ADDR_PUBLIC, false);
  }
#else
  BleIdentity identity;
  bool hasStableIdentity = loadOrCreateStableRandomIdentity(identity);
  if (hasStableIdentity) {
    NimBLEDevice::setOwnAddrType(BLE_OWN_ADDR_RANDOM, false);
  }
  NimBLEDevice::init(deviceName);
  NimBLEDevice::setCustomGapHandler(bleGapEventListener);
  if (hasStableIdentity && ble_hs_id_set_rnd(identity.address) == 0) {
    noteBleRandomIdentity(identity.address);
    formatBleAddress(identity.address, advertisedAddress,
                     sizeof(advertisedAddress));
    Serial.printf("BLE: Using %s persisted random static identity\n",
                  identity.created ? "new" : "existing");
  } else {
    Serial.println("BLE: Using stable controller identity fallback");
    NimBLEDevice::setOwnAddrType(BLE_OWN_ADDR_PUBLIC, false);
  }
#endif

  if constexpr (screen_configuration_protocol::MUSIC_SCREEN_ENABLED) {
    // The Music screen's link to the iPhone's media service needs a bond.
    // Nothing on this device requires encryption, so iOS is asked to pair
    // only when the rider taps Pair on that screen.
    apple_media::configureSecurity();
  } else {
    NimBLEDevice::setSecurityAuth(false, false, false);
    NimBLEDevice::deleteAllBonds();
  }
  installNimbleHostHooks();
  Serial.printf("BLE: Advertising identity address %s (bonding %s)\n",
                advertisedAddress[0] == '\0'
                    ? NimBLEDevice::getAddress().toString().c_str()
                    : advertisedAddress,
                screen_configuration_protocol::MUSIC_SCREEN_ENABLED
                    ? "for Music only" : "disabled");
}

// Second member of an explicit navigation clear (docs/ble-protocol.md).
static constexpr char kNavigationIdlePacket[] = "1|0|Navigation idle";

/**
 * @brief Parse navigation instruction data
 */
static void parseNavigationData(const std::string &data) {
  // The idle maneuver ends guidance; it is not a live maneuver. Stored as one,
  // every screen treated the rider as navigating and course-up Map +
  // Navigation deferred each frame while stationary. Clearing here also makes
  // the clear independent of when the route member reaches the UI task.
  if (data == kNavigationIdlePacket) {
    clearCurrentNavigationData();
    return;
  }

  // Format: "IconID|Distance|Action", with "<0x1F>Street" after the action
  // when the turn names its street (navigation_instruction_packet.hpp).
  const size_t firstPipe = data.find('|');
  const size_t secondPipe =
      firstPipe == std::string::npos ? std::string::npos
                                     : data.find('|', firstPipe + 1);

  if (firstPipe == std::string::npos || secondPipe == std::string::npos) {
    Serial.println("BLE: Invalid navigation data format");
    return;
  }

  NavigationData next{};
  next.iconID = atoi(data.substr(0, firstPipe).c_str());
  next.distance =
      atoi(data.substr(firstPipe + 1, secondPipe - firstPipe - 1).c_str());

  const std::string instruction = data.substr(secondPipe + 1);
  navigation_instruction_packet::split(instruction.data(), instruction.size(),
                                       next.action, next.street);
  currentNavData.publish(next);
  bleDebugStats.update([&](BLEDebugStats &stats) {
    stats.currentManeuver =
        next.distance > 0 || next.action[0] != '\0' || next.street[0] != '\0';
  });

  static std::string lastDiagnosticInstruction;
  static uint32_t lastDiagnosticNavigationRecordMs = 0;
  const uint32_t nowMs = millis();
  if (instruction != lastDiagnosticInstruction ||
      static_cast<uint32_t>(nowMs - lastDiagnosticNavigationRecordMs) >=
          30'000U) {
    lastDiagnosticInstruction = instruction;
    lastDiagnosticNavigationRecordMs = nowMs;
    char diagnosticFields[128] = {};
    snprintf(diagnosticFields, sizeof(diagnosticFields),
             "{\"messageBytes\":%u,\"routeLoaded\":true}",
             static_cast<unsigned>(instruction.size()));
    (void)ride_diagnostics::record(
        ride_diagnostics::Level::Info, "navigation", "maneuver_updated",
        diagnosticFields);
  }

#if FIRMWARE_DIAGNOSTICS
  Serial.printf("BLE Nav: Icon=%d, Dist=%dm, Action=%s, Street=%s\n",
                next.iconID, next.distance, next.action, next.street);
#endif
  ui_scheduler::notify(ui_scheduler::WakeReason::Ble);
}

static bool requireAuthenticated(const char *payloadName) {
  if (bleSessionAuthenticated) {
    return true;
  }

  bleDebugStats.updateWith([](BLEDebugStats &stats) {
    ++stats.rejectedUnauthenticatedCount;
    stats.lastRejectedUnauthenticatedMs = millis();
  });
  Serial.printf("BLE: Rejected %s: session is not authenticated\n",
                payloadName == nullptr ? "payload" : payloadName);
  return false;
}

static void notifyAuthResponse(const Link &target, const std::string &response,
                               bool receipt = false);
static bool sendProtectedAuthLocked(const Link &target, const std::string &message) {
  std::string encrypted;
  if (!target.signedIn() || target.session != deviceOwnership.sessionId(target) ||
      !deviceOwnership.protectAuthenticatedPayload(
          device_ownership::AuthenticatedChannel::Auth, message, encrypted, target))
    return false;
  notifyAuthResponse(target, encrypted);
  return true;
}

// Called only with the ownership mutex held. The session table and lease are
// the authority. The registry is the small, key-free publication read by
// transport and UI. Connection events never infer a role from the peer address.
enum class WriterChange { None, Lease, Session };

static WriterChange publishWriterLocked(uint32_t now, bool released = false) {
  // The lease fences commands, but retained sleep activity belongs to a
  // physical connection and its authenticated session. A quiet gap expires
  // the hold without losing the same rider's route on the next valid write.
  static Recipient activitySession{};
  const uint32_t generation = deviceOwnership.rideLeaseGeneration(now);
  const uint32_t before = rideDeliveryLeaseGenerationSnapshot.exchange(
      generation, std::memory_order_acq_rel);
  const bool sessionEnded = activitySession.session &&
      deviceOwnership.sessionId(activitySession.link) != activitySession.session;
  if (before == generation && !sessionEnded && !released) return WriterChange::None;
  const auto writer = deviceOwnership.rideWriter(now);
  const Recipient next{writer, writer.valid() ? deviceOwnership.sessionId(writer) : 0};
  const bool resetSession =
      sessionEnded || released || (next.session && next != activitySession);
  if (resetSession) {
    resetRideSessionGeneration();
    activitySession = next;
  } else {
    advanceRidePayloadGeneration();
  }
  withLinkRegistry(portMAX_DELAY, [&](Registry &r) { r.setWriter(writer); });
  return resetSession ? WriterChange::Session : WriterChange::Lease;
}

static void writerChanged(WriterChange change) {
  if (change == WriterChange::None) return;
  resetRideDeliveryTracking();
  // A lease gap fences queued commands, but the same authenticated rider
  // still owns the route, elevation, social markers and workout state.
  if (change == WriterChange::Lease) return;
  clearAuthenticatedBleGpsRideObservation();
  social_riders::reset();
  route_elevation_runtime::reset();
  resetRouteReferenceTrackSession();
  workout_telemetry_runtime::beginAuthenticatedResynchronization();
}

static void publishSessionsLocked(uint32_t now, bool deregistered = false,
                                  bool holdForReceipt = false) {
  const bool claimed = deviceOwnership.isClaimed();
  device_ownership::OwnerId validOwner{};
  const bool ownershipValid = deviceOwnership.validOwnerState(validOwner);
  ownershipStateValidSnapshot.store(ownershipValid, std::memory_order_release);
  const bool acceptsTwo = BICINO_TWO_LINK && claimed && ownershipValid &&
                          !firmware_maintenance::active();
  twoLinkAvailable.store(acceptsTwo);
  watchRegistered.store(deviceOwnership.hasWatchController());
  const uint32_t hold = ownership_disconnect_policy::holdMs(
      deregistered || holdForReceipt, firmware_maintenance::active());
  bool authenticated = false;
  withLinkRegistry(portMAX_DELAY, [&](Registry &r) {
    for (const Link &s : r.slots()) {
      if (!s.connected) continue;
      const uint64_t id = deviceOwnership.sessionId(s);
      const auto role = !id ? LinkRole::Unknown :
          deviceOwnership.isOwnerSession(s) ? LinkRole::Owner : LinkRole::Watch;
      const bool ended = s.signedIn() && !id;
      if (s.session != id || s.role != role)
        r.setSession(s, role, id, now);
      authenticated |= id != 0;
      if (deregistered || (ended && !s.media) ||
          (!ownershipValid &&
           (ended || s.media || s.bondProven || s.legacyBond))) {
        r.update(s, [&](Link &slot) {
          if (!ownershipValid || deregistered) {
            slot.media = false;
            slot.bondProven = false;
            slot.legacyBond = false;
          }
          if (ownership_disconnect_policy::acceptsRequest(slot.closing)) {
            slot.closing = true;
            slot.closeAt = now + hold;
            slot.localCause = static_cast<uint8_t>(
                ble_disconnect_diagnostics::LocalCause::OwnershipInvalidated);
          }
        });
      }
    }
  });
  bleSessionAuthenticated.store(authenticated);
  bleDebugStats.update([authenticated](BLEDebugStats &s) { s.authenticated = authenticated; });
  advertisingChanged.store(true);
}

static bool decodeSessionPayload(
    const Link &source, device_ownership::AuthenticatedChannel channel,
    const std::string &frame, std::string &payload, const char *payloadName,
    bool handshake, bool *wasScopedWatchSession = nullptr,
    bool *signedInTakeover = nullptr) {
  using Channel = device_ownership::AuthenticatedChannel;
  if (wasScopedWatchSession) *wasScopedWatchSession = false;
  if (signedInTakeover) *signedInTakeover = false;
  if (!source.connected || source.closing || !deviceOwnershipReady ||
      deviceOwnershipMutex == nullptr ||
      xSemaphoreTake(deviceOwnershipMutex, pdMS_TO_TICKS(100)) != pdTRUE)
    return false;
  const bool requiresFrame = deviceOwnership.isSessionAuthenticated(source);
  const bool current = lookupLink(source).owns(source.recipient()) &&
                       deviceOwnership.sessionId(source) == source.session;
  const bool validFrame = current &&
      ride_command_admission::mayDecode(handshake, deviceOwnershipReady,
                                        source.signedIn(), requiresFrame) &&
      (!requiresFrame ||
       deviceOwnership.unwrapAuthenticatedPayload(channel, frame, payload, source));
  const bool takeover = current && BICINO_EXPLICIT_LEASE && signedInTakeover &&
      ownership_disconnect_policy::isSignedInTakeoverHandshake(
          handshake, requiresFrame, validFrame, frame);
  if (takeover) *signedInTakeover = true;
  if (!requiresFrame || takeover) payload = frame;
  const uint32_t now = millis();
  bool accepted = validFrame || takeover;
  auto changed = WriterChange::None;
  const bool watch = deviceOwnership.isWatchRideSession(source);
  if (validFrame && requiresFrame && channel != Channel::Auth) {
    const auto policy = ble_session_policy::classify(channel, payload, watch);
    if (policy.valid && policy.kind == device_ownership::WriteKind::Capabilities &&
        payload.size() == 5) {
      const uint8_t version = static_cast<uint8_t>(payload[4]);
      if (version >= device_capabilities_protocol::EXPLICIT_LEASE_CLIENT_VERSION)
        deviceOwnership.declareExplicitLease(source);
      withLinkRegistry(portMAX_DELAY, [&](Registry &r) {
        r.update(source, [version](Link &s) { s.clientVersion = version; });
      });
      advertisingChanged.store(true);
    }
    accepted = policy.valid &&
        deviceOwnership.authorizeRideWrite(policy.effective, now, source, policy.kind);
    if (!accepted && !watch && policy.valid &&
        policy.kind == device_ownership::WriteKind::OwnerOperation &&
        deviceOwnership.watchLeads(now))
      sendProtectedAuthLocked(source, "ERROR|ride_active");
    changed = publishWriterLocked(now);
  }
  if (accepted && wasScopedWatchSession) *wasScopedWatchSession = watch;
  xSemaphoreGive(deviceOwnershipMutex);
  writerChanged(changed);
  if (!accepted) {
    bleDebugStats.updateWith([](BLEDebugStats &stats) {
      ++stats.rejectedUnauthenticatedCount;
      stats.lastRejectedUnauthenticatedMs = millis();
    });
    Serial.printf("BLE: Rejected %s: invalid frame, role, or controller lease\n",
                  payloadName == nullptr ? "payload" : payloadName);
  }
  return accepted;
}

// Deliberately distinct APIs: feature code cannot opt into handshake decoding.
static bool decodeProtectedCommand(
    const Link &source, device_ownership::AuthenticatedChannel channel,
    const std::string &frame, std::string &payload, const char *name,
    bool *scopedWatch = nullptr) {
  if (channel == device_ownership::AuthenticatedChannel::Auth) return false;
  return decodeSessionPayload(source, channel, frame, payload, name, false, scopedWatch);
}

static bool decodeOwnershipHandshake(const Link &source, const std::string &frame,
                                     std::string &payload, bool &signedInTakeover) {
  return decodeSessionPayload(source, device_ownership::AuthenticatedChannel::Auth,
                              frame, payload, "ownership command", true,
                              nullptr, &signedInTakeover);
}

static bool isNimbleCallbackContext();

// Waits for the ownership mutex. From a NimBLE callback the wait is bounded:
// the host task must keep answering ATT writes, because a write left without
// its response makes the phone drop the link after 15 s and leaves the next
// link's AUTH exchange unserved behind it (seen under transfer load, where the
// mutex was held for longer than that). A wait past the report threshold, and
// every timeout, records the task that held the mutex so the holder can be
// identified from the device log.
static constexpr uint32_t kOwnershipCallbackWaitMs = 1000;
static constexpr uint32_t kOwnershipWaitReportMs = 100;

static void recordOwnershipLockWait(const char *site, uint32_t waitedMs,
                                    bool taken, TaskHandle_t holder) {
  const char *holderName =
      holder == nullptr ? "none" : pcTaskGetName(holder);
  char fields[160] = {};
  const int written = std::snprintf(
      fields, sizeof(fields),
      "{\"phase\":\"%s\",\"durationMs\":%lu,\"state\":\"%s\","
      "\"reason\":\"%s\"}",
      site, static_cast<unsigned long>(waitedMs),
      holderName == nullptr ? "unknown" : holderName,
      taken ? "waited" : "timeout");
  if (written > 0 && static_cast<size_t>(written) < sizeof(fields)) {
    (void)ride_diagnostics::record(taken ? ride_diagnostics::Level::Info
                                         : ride_diagnostics::Level::Warning,
                                   "ble", "ownership_lock", fields);
  }
}

// The requested wait, capped to the callback limit when called from a NimBLE
// callback.
static TickType_t ownershipWaitTicks(TickType_t requested) {
  const TickType_t callbackLimit = pdMS_TO_TICKS(kOwnershipCallbackWaitMs);
  return isNimbleCallbackContext() ? std::min(requested, callbackLimit)
                                   : requested;
}

static void noteOwnershipLockWaited(const char *site, uint32_t waitedMs) {
  if (waitedMs >= kOwnershipWaitReportMs)
    recordOwnershipLockWait(site, waitedMs, true, nullptr);
}

static bool takeOwnershipMutex(TickType_t waitTicks, const char *site) {
  if (deviceOwnershipMutex == nullptr) return false;
  const uint32_t startedMs = millis();
  const bool taken =
      xSemaphoreTake(deviceOwnershipMutex, ownershipWaitTicks(waitTicks)) ==
      pdTRUE;
  const uint32_t waitedMs = millis() - startedMs;
  if (!taken) {
    recordOwnershipLockWait(site, waitedMs, false,
                            xSemaphoreGetMutexHolder(deviceOwnershipMutex));
    return false;
  }
  noteOwnershipLockWaited(site, waitedMs);
  return true;
}

// Execution and revocation are serialized by the ownership mutex. Admission to
// the queue is provisional; configuration persists only after an authorized
// apply, and the caller performs that flash write after this lock is released.
bool BLENavigationServer::applyAuthorizedRideCommand(
    ride_command_admission::Authorization admitted,
    bool (*apply)(void *), void *context) {
  if (!deviceOwnershipReady || deviceOwnershipMutex == nullptr) return false;
  const uint32_t waitStartedMs = millis();
  if (xSemaphoreTake(deviceOwnershipMutex, ownershipWaitTicks(portMAX_DELAY)) !=
      pdTRUE) {
    recordOwnershipLockWait("ride_command", millis() - waitStartedMs, false,
                            xSemaphoreGetMutexHolder(deviceOwnershipMutex));
    return false;
  }
  noteOwnershipLockWaited("ride_command", millis() - waitStartedMs);
  const ride_command_admission::Authorization current{
      ridePayloadGeneration.load(std::memory_order_acquire),
      deviceOwnership.rideLeaseGeneration(millis())};
  const bool accepted = ride_command_admission::mayApply(
      admitted, current, bleSessionAuthenticated &&
                            deviceOwnership.rideWriter(millis()).valid()) &&
      apply(context);
  xSemaphoreGive(deviceOwnershipMutex);
  return accepted;
}

static bool admitRideAutomationFrame(const uint8_t *data, size_t length) {
  return ride_automation_runtime::ingestTransportFrame(data, length, millis(),
      {ridePayloadGeneration.load(std::memory_order_acquire),
       rideDeliveryLeaseGenerationSnapshot.load(std::memory_order_acquire)});
}

static bool isHexNonce(const char *nonce) {
  if (nonce == nullptr || strlen(nonce) != 32) {
    return false;
  }

  for (size_t i = 0; i < 32; i++) {
    if (!isxdigit((unsigned char)nonce[i])) {
      return false;
    }
  }

  return true;
}

static bool hmacSha256Hex(const char *message, char *outHex,
                          size_t outHexSize) {
  static const unsigned char authKey[] = "BikeComputer BLE v1 local pairing key";
  unsigned char digest[32];
  const mbedtls_md_info_t *mdInfo =
      mbedtls_md_info_from_type(MBEDTLS_MD_SHA256);

  if (message == nullptr || outHex == nullptr || outHexSize < 65 ||
      mdInfo == nullptr) {
    return false;
  }

  int result = mbedtls_md_hmac(mdInfo, authKey, strlen((const char *)authKey),
                               (const unsigned char *)message, strlen(message),
                               digest);
  if (result != 0) {
    return false;
  }

  static const char hex[] = "0123456789abcdef";
  for (size_t i = 0; i < sizeof(digest); i++) {
    outHex[i * 2] = hex[(digest[i] >> 4) & 0x0F];
    outHex[(i * 2) + 1] = hex[digest[i] & 0x0F];
  }
  outHex[64] = '\0';
  return true;
}

static bool constantTimeEquals(const char *a, const char *b) {
  if (a == nullptr || b == nullptr) {
    return false;
  }

  size_t aLen = strlen(a);
  size_t bLen = strlen(b);
  if (aLen != bLen) {
    return false;
  }

  unsigned char diff = 0;
  for (size_t i = 0; i < aLen; i++) {
    diff |= (unsigned char)(a[i] ^ b[i]);
  }
  return diff == 0;
}

// BEGIN deferred notification enqueue
static uint16_t subscriptionFor(NimBLECharacteristic *characteristic) {
  if (characteristic == authCharacteristic) return kAuthSubscription;
  if (characteristic == mapTransferStatusCharacteristic) return kNavigationSubscription;
  if (characteristic == screenConfigurationCharacteristic) return kScreenSubscription;
  // Only automation, navigation, auth and screen configuration send frames.
  return kAutomationSubscription;
}

static bool enqueueDeferredNotification(
    NimBLECharacteristic *characteristic, const Link &link,
    const uint8_t *data, size_t length,
    NotificationKind kind = NotificationKind::Control, bool receipt = false) {
  if (!deferredNotificationEventReady.load(std::memory_order_acquire))
    return false;
  portENTER_CRITICAL(&deferredNotificationMux);
  const bool queued = notificationQueues.enqueue(
      link, characteristic, subscriptionFor(characteristic), data, length, kind, receipt);
  portEXIT_CRITICAL(&deferredNotificationMux);
  if (queued) {
    deferredNotificationEventPending.store(true, std::memory_order_release);
    ui_scheduler::notify(ui_scheduler::WakeReason::Ble);
  } else if (kind == NotificationKind::Control) {
    deferredNotificationDrops.fetch_add(1, std::memory_order_relaxed);
  }
  return queued;
}

static uint8_t deferredNotificationDepth() {
  portENTER_CRITICAL(&deferredNotificationMux);
  const uint8_t depth = notificationQueues.depth();
  portEXIT_CRITICAL(&deferredNotificationMux);
  return depth;
}

static uint8_t deferredNotificationAvailableCapacity(
    const Link &target, NotificationKind kind = NotificationKind::Bulk) {
  portENTER_CRITICAL(&deferredNotificationMux);
  const uint8_t available = notificationQueues.available(target, kind);
  portEXIT_CRITICAL(&deferredNotificationMux);
  return available;
}

static uint8_t deferredNotificationAvailableCapacity(
    NotificationKind kind = NotificationKind::Bulk) {
  return deferredNotificationAvailableCapacity(ownerLink(), kind);
}
// END deferred notification enqueue

static void scheduleDeferredNotificationEvent() {
  if (!deferredNotificationEventReady.load(std::memory_order_acquire) ||
      !deferredNotificationEventPending.load(std::memory_order_acquire)) {
    return;
  }
  bool expected = false;
  if (!deferredNotificationEventScheduled.compare_exchange_strong(
          expected, true, std::memory_order_acq_rel,
          std::memory_order_acquire)) {
    return;
  }
  // This is the only producer-side call into NimBLE's default event queue.
  // It runs on the Arduino/LVGL owner task, after any NimBLE callback that
  // published the deferred frame has returned.
  ble_npl_eventq_put(nimble_port_get_dflt_eventq(),
                     &deferredNotificationEvent);
}

static ble_notification_dispatch_policy::TransportResult
sendWireNotification(NimBLECharacteristic *characteristic,
                     Recipient recipient, uint16_t subscription,
                     const uint8_t *data, size_t length, const char *label) {
  const uint16_t connectionHandle = recipient.link.handle;
  using ble_notification_dispatch_policy::TransportResult;
  if (characteristic == nullptr || data == nullptr || length == 0 ||
      notificationTransportMutex == nullptr) {
    return TransportResult::Drop;
  }
  if (xSemaphoreTake(notificationTransportMutex, pdMS_TO_TICKS(100)) !=
      pdTRUE) {
    return TransportResult::Retry;
  }
  const auto target = lookupLink(recipient.link);
  if (!target.owns(recipient) || !(target.subscriptions & subscription)) {
    xSemaphoreGive(notificationTransportMutex);
    return TransportResult::Drop;
  }
  uint16_t peerMtu = 23;
  NimBLEService *service = characteristic->getService();
  NimBLEServer *server = service == nullptr ? nullptr : service->getServer();
  if (server != nullptr) {
    peerMtu = server->getPeerMTU(connectionHandle);
  }
  if (peerMtu < 3 || length > static_cast<size_t>(peerMtu - 3)) {
    Serial.printf("BLE: %s notification needs ATT MTU %u; peer negotiated %u\n",
                  label == nullptr ? "wire" : label,
                  static_cast<unsigned>(length + 3), peerMtu);
    xSemaphoreGive(notificationTransportMutex);
    return TransportResult::Drop;
  }

  if (!ble_notification_dispatch_policy::canAllocateNotification(
          os_msys_num_free())) {
    xSemaphoreGive(notificationTransportMutex);
    return TransportResult::Retry;
  }
  os_mbuf *payload =
      ble_hs_mbuf_from_flat(data, static_cast<uint16_t>(length));
  if (payload == nullptr) {
    xSemaphoreGive(notificationTransportMutex);
    return TransportResult::Retry;
  }

  // Recheck after allocation: a large frame may consume a chain, and RX can
  // allocate concurrently. Keep the exact authenticated frame in our queue
  // until the host has room, without starving acknowledged control writes.
  if (!ble_notification_dispatch_policy::canDispatchNotification(
          os_msys_num_free())) {
    os_mbuf_free_chain(payload);
    xSemaphoreGive(notificationTransportMutex);
    return TransportResult::Retry;
  }

  // Do not publish encrypted bytes as a shared characteristic value.
  // NimBLE serializes connection callbacks with this host event.
  if (!lookupLink(recipient.link).owns(recipient)) {
    os_mbuf_free_chain(payload);
    xSemaphoreGive(notificationTransportMutex);
    return TransportResult::Drop;
  }
  // NimBLE-Arduino 1.4's characteristic notify() API returns void and drops
  // the host result. Use the underlying free-form server notification so a
  // finite ATT/L2CAP buffer condition can preserve and retry this exact frame.
  int result;
  {
    // The controller can hold the host task here while its buffers drain.
    HostActivityScope activity("notify");
    result = ble_gatts_notify_custom(connectionHandle,
                                     characteristic->getHandle(), payload);
  }
  xSemaphoreGive(notificationTransportMutex);
  if (result == 0) {
    return TransportResult::Sent;
  }
  if (result == BLE_HS_EAGAIN || result == BLE_HS_ENOMEM ||
      result == BLE_HS_EBUSY || result == BLE_HS_ENOMEM_EVT) {
    return TransportResult::Retry;
  }
  Serial.printf("BLE: %s notification dropped by host rc=%d\n",
                label == nullptr ? "wire" : label, result);
  return TransportResult::Drop;
}

static bool isNimbleCallbackContext() {
  return nimbleCallbackTask.load(std::memory_order_acquire) ==
         xTaskGetCurrentTaskHandle();
}

static void processDeferredNotifications() {
  using ble_notification_dispatch_policy::TransportResult;
  const uint32_t dropped =
      deferredNotificationDrops.exchange(0, std::memory_order_acq_rel);
  if (dropped != 0) {
    Serial.printf("BLE: Deferred notification queue dropped=%lu\n",
                  static_cast<unsigned long>(dropped));
  }
  DeferredNotification pending;
  portENTER_CRITICAL(&deferredNotificationMux);
  const bool ready = notificationQueues.next(pending);
  portEXIT_CRITICAL(&deferredNotificationMux);
  if (!ready) return;
  const TransportResult result = sendWireNotification(
      pending.characteristic, pending.recipient, pending.subscription,
      pending.payload, pending.length, "deferred");
  const auto decision =
      ble_notification_dispatch_policy::decideAfterAttempt(result, 1);
  portENTER_CRITICAL(&deferredNotificationMux);
  notificationQueues.complete(pending, decision.consumeHead,
                              result == TransportResult::Drop);
  const bool continueLater = notificationQueues.depth() != 0;
  portEXIT_CRITICAL(&deferredNotificationMux);
  if (continueLater) {
    deferredNotificationEventPending.store(true, std::memory_order_release);
  }
}

static void deferredNotificationEventHandler(struct ble_npl_event *event) {
  (void)event;
  HostActivityScope activity("deferred_drain");
  // Clear the pending hint before draining, but keep the scheduling gate held
  // until the handler is done. A producer that races the drain therefore
  // leaves a pending hint for the owner task without queueing a second copy
  // of this event while it is executing.
  deferredNotificationEventPending.store(false, std::memory_order_release);
  // This callback runs on NimBLE's pinned host task. All transport calls below
  // therefore enter the host mutex only after the incoming ATT callback has
  // returned.
  processDeferredNotifications();
  deferredNotificationEventScheduled.store(false, std::memory_order_release);
  if (deferredNotificationEventPending.load(std::memory_order_acquire) ||
      pendingMapTransferStatusContinuation.load(std::memory_order_acquire) ||
      pendingDeviceTransferStatusContinuation.load(
          std::memory_order_acquire) ||
      pendingRendererDiagnosticsContinuation.load(
          std::memory_order_acquire)) {
    ui_scheduler::notify(ui_scheduler::WakeReason::Ble);
  }
}

static void notifyAuthResponse(const Link &target, const std::string &response,
                               bool receipt) {
  constexpr size_t kMaximumOwnershipNotificationBytes = 182;
  if (authCharacteristic == nullptr || response.empty() ||
      response.size() > kMaximumOwnershipNotificationBytes) {
    if (response.size() > kMaximumOwnershipNotificationBytes) {
      Serial.printf("BLE: Ownership response too large: %u bytes\n",
                    static_cast<unsigned>(response.size()));
    }
    return;
  }
  const auto *data = reinterpret_cast<const uint8_t *>(response.data());
  (void)enqueueDeferredNotification(authCharacteristic, target, data,
                                    response.size(), NotificationKind::Control, receipt);
}

static void completeBleSessionAuthentication(const Link &link) {
  bleSessionAuthenticated = true;
  bleDebugStats.updateWith([](BLEDebugStats &stats) {
    stats.authenticated = true;
    ++stats.authSuccessCount;
    stats.lastAuthSuccessMs = millis();
  });
  ride_diagnostics::record(ride_diagnostics::Level::Info, "ble",
                           "authenticated", "{}");
  if (link.role == LinkRole::Owner) rebindTransferAfterLinkGrace();
  queueOwnershipUiUpdate();
}

// BEGIN authenticated notification admission
// (compiled on the host by tools/tests/test_ride_acknowledgement_fence.py)
enum class AuthenticatedNotifyResult : uint8_t {
  Queued,
  // The expected session or ride lease no longer holds: the payload belongs
  // to an earlier controller and must never be sent.
  Fenced,
  // Not sendable right now: lock busy, session down or queue full.
  Unavailable,
};

static AuthenticatedNotifyResult notifyAuthenticatedPayloadResult(
    NimBLECharacteristic *characteristic,
    device_ownership::AuthenticatedChannel channel, const uint8_t *data,
    size_t length, ride_command_admission::Authorization expected,
    NotificationKind kind = NotificationKind::Control, Recipient target = {}) {
  if (characteristic == nullptr || data == nullptr ||
      !bleSessionAuthenticated || !deviceOwnershipReady ||
      deviceOwnershipMutex == nullptr || notificationTransportMutex == nullptr ||
      xSemaphoreTake(deviceOwnershipMutex,
                     isNimbleCallbackContext() ? 0 : pdMS_TO_TICKS(100)) !=
          pdTRUE) {
    return AuthenticatedNotifyResult::Unavailable;
  }
  struct ReleaseOwnership {
    ~ReleaseOwnership() { xSemaphoreGive(deviceOwnershipMutex); }
  } release;
  // The fence runs under the same lock that admits the notification, so a
  // session or lease replaced at any earlier moment is seen here.
  const Link link = target.link.valid() ? lookupLink(target.link)
      : expected.sessionGeneration ? writerLink() : ownerLink();
  if (!link.signedIn() || link.closing || (target.link.valid() && !link.owns(target)) ||
      (expected.sessionGeneration != 0 && !link.writer) ||
      deviceOwnership.sessionId(link) != link.session) {
    return AuthenticatedNotifyResult::Fenced;
  }
  if (expected.sessionGeneration != 0 &&
      !ride_command_admission::mayApply(
          expected, {ridePayloadGeneration.load(std::memory_order_acquire),
                     deviceOwnership.authenticatedRideLeaseGeneration(millis(), link)},
          deviceOwnership.isSessionAuthenticated(link))) {
    return AuthenticatedNotifyResult::Fenced;
  }
  // Avoid spending a sequence number if a concurrent reply took space.
  if (kind == NotificationKind::Bulk &&
      deferredNotificationAvailableCapacity(link, kind) == 0) {
    return AuthenticatedNotifyResult::Unavailable;
  }
  std::string frame;
  const std::string payload(reinterpret_cast<const char *>(data), length);
  const bool protectedPayload = deviceOwnership.protectAuthenticatedPayload(
      channel, payload, frame, link);
  if (!protectedPayload) {
    return AuthenticatedNotifyResult::Unavailable;
  }
  const uint8_t *frameData =
      reinterpret_cast<const uint8_t *>(frame.data());
  // Queue before releasing the ownership lock so a callback or UI-side sender
  // cannot publish a later sequence before this frame is visible to the host
  // task. The event queue also serializes every outbound NimBLE call.
  const bool sent = enqueueDeferredNotification(
      characteristic, link, frameData, frame.size(), kind);
  return sent ? AuthenticatedNotifyResult::Queued
              : AuthenticatedNotifyResult::Unavailable;
}
// END authenticated notification admission

// BEGIN authenticated notification wrappers
static bool notifyAuthenticatedPayload(
    NimBLECharacteristic *characteristic,
    device_ownership::AuthenticatedChannel channel, const uint8_t *data,
    size_t length, const char *label,
    ride_command_admission::Authorization expected = {},
    NotificationKind kind = NotificationKind::Control, Recipient target = {}) {
  (void)label;
  return notifyAuthenticatedPayloadResult(characteristic, channel, data,
                                          length, expected, kind, target) ==
         AuthenticatedNotifyResult::Queued;
}

static bool notifyAuthenticatedNavigation(
    NimBLECharacteristic *characteristic, const uint8_t *data, size_t length,
    NotificationKind kind, Recipient target) {
  return notifyAuthenticatedPayload(
      characteristic, device_ownership::AuthenticatedChannel::Navigation,
      data, length, "navigation", {}, kind, target);
}
// END authenticated notification wrappers

static void resetScreenConfigurationTransport() {
  if (screenConfigurationMutex != nullptr &&
      xSemaphoreTake(screenConfigurationMutex, pdMS_TO_TICKS(100)) == pdTRUE) {
    screenConfigurationUpload.reset();
    pendingScreenConfiguration = {};
    screenCommitPending.store(false);
    xSemaphoreGive(screenConfigurationMutex);
  }
  // Outgoing snapshot/ACK state and the legacy debounce are owned by the UI
  // task. Ask that task to clear them instead of writing the same fields from
  // NimBLE's callback task.
  screenConfigurationResetRequested.store(true, std::memory_order_release);
}

static void queueScreenConfigurationAcknowledgement(
    uint32_t requestID, const screen_configuration::CommitOutcome &outcome) {
  screenConfigurationAckRequestID = requestID;
  screenConfigurationAckOutcome = outcome;
  screenConfigurationAckPending = true;
}

static void queueScreenActivationResult(
    uint32_t requestID,
    screen_configuration_protocol::ScreenActivationResult result,
    uint32_t activeInstanceID, uint8_t activeType) {
  screenActivationResultPending =
      screen_configuration_protocol::encodeActivationResult(
          requestID, result, activeInstanceID, activeType,
          screenActivationResultFrame.data(),
          screenActivationResultFrame.size()) != 0;
}

static bool supportsScreenMapDetails(uint8_t clientVersion, bool screens = true) {
  return device_capabilities_protocol::supportsMap3DDetails(
      clientVersion, screens, map_visual_style::kSupports3DDetails);
}

static bool beginScreenConfigurationSnapshot(uint32_t requestID) {
  if (screenConfigurationSnapshotActive.load(std::memory_order_acquire) ||
      requestID == 0)
    return false;
  const auto &snapshot = screen_configuration::activeSnapshot();
  const auto owner = ownerLink();
  const std::size_t length = screen_configuration_protocol::encodeDocument(
      snapshot.document, outgoingScreenConfiguration.document.data(),
      outgoingScreenConfiguration.document.size(),
      supportsScreenMapDetails(owner.clientVersion));
  const uint16_t peerMtu = owner.mtu;
  const std::size_t wireBytes = std::min<std::size_t>(
      kDeferredNotificationBytes, peerMtu >= 3 ? peerMtu - 3 : 0);
  const std::size_t overhead =
      ride_ble_protocol_generated::PROTECTED_FRAME_OVERHEAD +
      screen_configuration_protocol::CHUNK_HEADER_BYTES;
  if (length == 0 || wireBytes <= overhead)
    return false;
  const std::size_t payloadBytes = wireBytes - overhead;
  const std::size_t chunkCount = (length + payloadBytes - 1) / payloadBytes;
  if (chunkCount == 0 ||
      chunkCount > screen_configuration_protocol::MAX_CHUNKS)
    return false;
  outgoingScreenConfiguration.active = true;
  outgoingScreenConfiguration.requestID = requestID;
  outgoingScreenConfiguration.revision = snapshot.revision;
  outgoingScreenConfiguration.documentLength = length;
  outgoingScreenConfiguration.chunkPayloadBytes = payloadBytes;
  outgoingScreenConfiguration.chunkCount = static_cast<uint8_t>(chunkCount);
  outgoingScreenConfiguration.nextChunk = 0;
  screenConfigurationSnapshotActive.store(true,
                                          std::memory_order_release);
  return true;
}

static void pumpScreenConfigurationControlReplies() {
  if (!screen_configuration::isReady() ||
      screenConfigurationCharacteristic == nullptr) {
    screenActivationResultPending = false;
    screenConfigurationAckPending = false;
    return;
  }
  if (screenActivationResultPending &&
      deferredNotificationAvailableCapacity(NotificationKind::Control) > 0) {
    if (notifyAuthenticatedPayload(
            screenConfigurationCharacteristic,
            device_ownership::AuthenticatedChannel::ScreenConfiguration,
            screenActivationResultFrame.data(),
            screenActivationResultFrame.size(), "screen activation result", {}, NotificationKind::Control, screenReplyTarget)) {
      screenActivationResultPending = false;
    }
  }
  if (screenConfigurationAckPending &&
      deferredNotificationAvailableCapacity(NotificationKind::Control) > 0) {
    uint8_t frame[screen_configuration_protocol::ACK_BYTES]{};
    const std::size_t length =
        screen_configuration_protocol::encodeAcknowledgement(
            screenConfigurationAckRequestID,
            static_cast<
                ride_ble_protocol_generated::ScreenConfigurationResult>(
                screenConfigurationAckOutcome.result),
            screenConfigurationAckOutcome.revision,
            screenConfigurationAckOutcome.documentCRC, frame,
            sizeof(frame));
    if (length == 0 || notifyAuthenticatedPayload(
                           screenConfigurationCharacteristic,
                           device_ownership::AuthenticatedChannel::
                               ScreenConfiguration,
                           frame, length, "screen configuration ack", {}, NotificationKind::Control, screenReplyTarget)) {
      screenConfigurationAckPending = false;
    }
  }
}

static void pumpScreenConfigurationNotifications() {
  if (!screen_configuration::isReady() ||
      screenConfigurationCharacteristic == nullptr ||
      deferredNotificationAvailableCapacity(NotificationKind::Control) == 0)
    return;
  if (screenActivationResultPending || screenConfigurationAckPending) {
    pumpScreenConfigurationControlReplies();
    return;
  }
  if (!outgoingScreenConfiguration.active ||
      !ble_notification_dispatch_policy::canQueueChunk(
          deferredNotificationAvailableCapacity(NotificationKind::Control)))
    return;
  const std::size_t offset =
      outgoingScreenConfiguration.nextChunk *
      outgoingScreenConfiguration.chunkPayloadBytes;
  const std::size_t remaining =
      outgoingScreenConfiguration.documentLength - offset;
  const std::size_t payloadLength = std::min(
      remaining, outgoingScreenConfiguration.chunkPayloadBytes);
  uint8_t frame[kDeferredNotificationBytes]{};
  const std::size_t length = screen_configuration_protocol::encodeChunk(
      ride_ble_protocol_generated::SCREEN_CONFIGURATION_DOWNLOAD_MAGIC,
      outgoingScreenConfiguration.requestID,
      outgoingScreenConfiguration.revision,
      outgoingScreenConfiguration.nextChunk,
      outgoingScreenConfiguration.chunkCount,
      outgoingScreenConfiguration.document.data() + offset, payloadLength,
      frame, sizeof(frame));
  if (length == 0 || !notifyAuthenticatedPayload(
                         screenConfigurationCharacteristic,
                         device_ownership::AuthenticatedChannel::
                             ScreenConfiguration,
                         frame, length, "screen configuration snapshot",
                         {}, NotificationKind::Bulk, screenReplyTarget)) {
    return;
  }
  ++outgoingScreenConfiguration.nextChunk;
  if (outgoingScreenConfiguration.nextChunk ==
      outgoingScreenConfiguration.chunkCount) {
    outgoingScreenConfiguration.active = false;
    screenConfigurationSnapshotActive.store(false,
                                            std::memory_order_release);
  }
}

static void processPendingScreenConfiguration() {
  if (!screen_configuration::isReady() ||
      screenConfigurationMutex == nullptr)
    return;
  if (screenConfigurationResetRequested.exchange(
          false, std::memory_order_acq_rel)) {
    outgoingScreenConfiguration = {};
    screenConfigurationSnapshotActive.store(false,
                                            std::memory_order_release);
    screenConfigurationAckPending = false;
    screenReplyTarget = {};
    screenActivationResultPending = false;
    screen_configuration::resetTransferState();
  }
  screen_configuration_protocol::MusicEdit music{};
  bool supportsMapDetails = false;
  uint32_t snapshotRequestID = 0;
  uint32_t uploadRequestID = 0;
  uint32_t baseRevision = 0;
  std::size_t documentLength = 0;
  uint32_t rejectedRequestID = 0;
  screen_configuration::CommitResult rejectedResult =
      screen_configuration::CommitResult::Malformed;
  bool activationReady = false;
  screen_configuration_protocol::ActivationRequest activation{};
  uint32_t activationRejectedRequestID = 0;
  screen_configuration_protocol::ScreenActivationResult
      activationRejectedResult =
          screen_configuration_protocol::ScreenActivationResult::Malformed;
  if (xSemaphoreTake(screenConfigurationMutex, 0) == pdTRUE) {
    if (pendingScreenConfiguration.source.session)
      screenReplyTarget = pendingScreenConfiguration.source;
    // Activation results use their own slot, so a pending document
    // acknowledgement never delays switching the visible screen.
    if (screenActivationResultPending) {
      // Leave the next activation staged until its predecessor's result is
      // accepted by the deferred notification queue.
    } else if (pendingScreenConfiguration.activationRejectionReady) {
      activationRejectedRequestID =
          pendingScreenConfiguration.activationRejectedRequestID;
      activationRejectedResult =
          pendingScreenConfiguration.activationRejectedResult;
      pendingScreenConfiguration.activationRejectionReady = false;
    } else if (pendingScreenConfiguration.activationRequested) {
      activation = pendingScreenConfiguration.activation;
      activationReady = true;
      pendingScreenConfiguration.activationRequested = false;
    }
    // Consume at most one control result per pass. This keeps the single
    // bounded ACK slot from being overwritten when a busy/malformed request,
    // a completed upload, and a snapshot request arrive close together.
    if (screenConfigurationAckPending) {
      // Leave all pending work staged until the queued acknowledgement is
      // accepted by the deferred notification queue.
    } else if (pendingScreenConfiguration.acknowledgementReady) {
      rejectedRequestID =
          pendingScreenConfiguration.acknowledgementRequestID;
      rejectedResult = pendingScreenConfiguration.acknowledgementResult;
      pendingScreenConfiguration.acknowledgementReady = false;
    } else if (pendingScreenConfiguration.uploadReady) {
      uploadRequestID = pendingScreenConfiguration.uploadRequestID;
      music = pendingScreenConfiguration.music;
      supportsMapDetails = pendingScreenConfiguration.supportsMapDetails;
      baseRevision = pendingScreenConfiguration.baseRevision;
      documentLength = pendingScreenConfiguration.documentLength;
      std::memcpy(processingScreenConfigurationDocument.data(),
                  pendingScreenConfiguration.document.data(), documentLength);
      pendingScreenConfiguration.uploadReady = false;
    } else if (pendingScreenConfiguration.snapshotRequested &&
               !screenConfigurationSnapshotActive.load(
                   std::memory_order_acquire)) {
      snapshotRequestID = pendingScreenConfiguration.snapshotRequestID;
      pendingScreenConfiguration.snapshotRequested = false;
    }
    xSemaphoreGive(screenConfigurationMutex);
  }
  if (screenReplyTarget.session && !ownerLink().owns(screenReplyTarget)) {
    if (uploadRequestID) screenCommitPending.store(false);
    screenConfigurationResetRequested.store(true);
    return;
  }
  if (snapshotRequestID != 0 &&
      !beginScreenConfigurationSnapshot(snapshotRequestID)) {
    screen_configuration::CommitOutcome busy{};
    busy.result = screen_configuration::CommitResult::Busy;
    busy.revision = screen_configuration::activeSnapshot().revision;
    queueScreenConfigurationAcknowledgement(snapshotRequestID, busy);
  }
  if (rejectedRequestID != 0) {
    screen_configuration::CommitOutcome rejected{};
    rejected.result = rejectedResult;
    rejected.revision = screen_configuration::activeSnapshot().revision;
    queueScreenConfigurationAcknowledgement(rejectedRequestID, rejected);
    Serial.printf("BLE screens: request=%lu result=%u revision=%lu bytes=0\n",
                  static_cast<unsigned long>(rejectedRequestID),
                  static_cast<unsigned>(rejectedResult),
                  static_cast<unsigned long>(rejected.revision));
  }
  if (activationRejectedRequestID != 0) {
    queueScreenActivationResult(
        activationRejectedRequestID, activationRejectedResult, 0,
        screen_configuration_protocol::ACTIVATION_NO_SCREEN_TYPE);
  } else if (activationReady) {
    uint32_t activeInstanceID = 0;
    uint8_t activeType =
        screen_configuration_protocol::ACTIVATION_NO_SCREEN_TYPE;
    const auto result =
        activateMainScreen(activation, activeInstanceID, activeType);
    if (result ==
            screen_configuration_protocol::ScreenActivationResult::Switched ||
        result == screen_configuration_protocol::ScreenActivationResult::
                      AlreadyActive) {
      appScreenActivationActivity();
    }
    queueScreenActivationResult(activation.requestID, result, activeInstanceID,
                                activeType);
    Serial.printf("BLE screens: activation=%lu action=%u result=%u "
                  "instance=%lu type=%u\n",
                  static_cast<unsigned long>(activation.requestID),
                  static_cast<unsigned>(activation.action),
                  static_cast<unsigned>(result),
                  static_cast<unsigned long>(activeInstanceID),
                  static_cast<unsigned>(activeType));
  }
  if (uploadRequestID != 0) {
    const auto outcome = screen_configuration::commit(
        uploadRequestID, baseRevision,
        processingScreenConfigurationDocument.data(), documentLength, music,
        supportsMapDetails);
    screenCommitPending.store(false);
    if (outcome.published)
      applyDeviceScreenConfiguration();
    queueScreenConfigurationAcknowledgement(uploadRequestID, outcome);
    Serial.printf(
        "BLE screens: request=%lu result=%u revision=%lu bytes=%u\n",
        static_cast<unsigned long>(uploadRequestID),
        static_cast<unsigned>(outcome.result),
        static_cast<unsigned long>(outcome.revision),
        static_cast<unsigned>(documentLength));
  }
  if (screen_configuration::processLegacySettings(mapRenderSettings,
                                                   millis())) {
    applyDeviceScreenConfiguration();
  }
  pumpScreenConfigurationNotifications();
}

static uint32_t currentAuthoritativeRideLeaseGeneration(
    TickType_t waitTicks) {
  if (!deviceOwnershipReady || deviceOwnershipMutex == nullptr ||
      xSemaphoreTake(deviceOwnershipMutex, waitTicks) != pdTRUE) {
    return 0;
  }
  const uint32_t leaseGeneration =
      deviceOwnership.rideLeaseGeneration(millis());
  xSemaphoreGive(deviceOwnershipMutex);
  return leaseGeneration;
}

// BEGIN deferred ride acknowledgement
// (compiled on the host by tools/tests/test_ride_acknowledgement_fence.py)
//
// An acknowledgement whose notification could not be queued: inside NimBLE
// callbacks the ownership lock is tried without waiting, and the deferred
// queue is bounded. The phone holds every other write behind a pending
// acknowledgement and, before its retry fix, reconnected when that retry could
// not be admitted (GNSS bench, 2026-11-18). The loop task therefore resends the
// latest failed acknowledgement a few times; the phone ignores a duplicate by
// command ID.
//
// Each resend is fenced by the session and ride lease the acknowledgement was
// made for, checked under the ownership lock that admits the notification
// (notifyAuthenticatedPayloadResult). A link or lease replaced at any moment
// before that lock therefore retires the acknowledgement instead of letting it
// enter the new session.
struct PendingRideAcknowledgement {
  uint8_t payload[ride_delivery_protocol::ACK_SIZE]{};
  ride_command_admission::Authorization authorization{};
  Recipient recipient{};
  uint8_t commandClass = 0;
  uint8_t attempts = 0;
  uint32_t pendingSince = 0;
  bool pending = false;
};
static PendingRideAcknowledgement pendingRideAcknowledgement;
static portMUX_TYPE pendingRideAcknowledgementMux =
    portMUX_INITIALIZER_UNLOCKED;
static constexpr uint8_t kRideAcknowledgementResends = 3;
// Well inside the phone's five-second application acknowledgement timeout.
static constexpr uint32_t kRideAcknowledgementWaitMs = 1000;

static void recordRideAcknowledgementResend(const char *phase,
                                            uint8_t commandClass,
                                            uint32_t leaseGeneration,
                                            uint8_t attempt) {
  char fields[128] = {};
  const int written = std::snprintf(
      fields, sizeof(fields),
      "{\"phase\":\"%s\",\"commandClass\":%u,\"leaseGeneration\":%lu,"
      "\"attempt\":%u,\"queueDepth\":%u}",
      phase, static_cast<unsigned>(commandClass),
      static_cast<unsigned long>(leaseGeneration),
      static_cast<unsigned>(attempt),
      static_cast<unsigned>(deferredNotificationDepth()));
  if (written > 0 && static_cast<size_t>(written) < sizeof(fields)) {
    (void)ride_diagnostics::record(
        std::strcmp(phase, "resent") == 0 ? ride_diagnostics::Level::Info
                                          : ride_diagnostics::Level::Warning,
        "ble", "ride_command_ack_resend", fields);
  }
}

static void notifyRideDeliveryAcknowledgement(
    const ride_delivery_protocol::Acknowledgement &acknowledgement) {
  uint8_t payload[ride_delivery_protocol::ACK_SIZE]{};
  const size_t length = ride_delivery_protocol::encodeAcknowledgement(
      acknowledgement, payload, sizeof(payload));
  if (length != ride_delivery_protocol::ACK_SIZE) {
    Serial.println("BLE Ride Delivery: acknowledgement encoding failed");
    return;
  }
  // The session, lease and writer link this acknowledgement belongs to. The
  // lease is the one the command was admitted or noted under. The session and
  // writer are read once here, where the outcome is emitted, so capacity checks
  // and retries stay pinned to the same authorized recipient and an already
  // fenced session never schedules retries.
  const Link writer = writerLink();
  const ride_command_admission::Authorization authorization{
      ridePayloadGeneration.load(std::memory_order_acquire),
      acknowledgement.leaseGeneration};
  if (!writer.signedIn() || authorization.sessionGeneration == 0 ||
      authorization.leaseGeneration == 0) {
    return;
  }
  const Recipient recipient = writer.recipient();
  const AuthenticatedNotifyResult result = notifyAuthenticatedPayloadResult(
      mapTransferStatusCharacteristic,
      device_ownership::AuthenticatedChannel::Navigation, payload, length,
      authorization, NotificationKind::Control, recipient);
  if (result == AuthenticatedNotifyResult::Queued ||
      result == AuthenticatedNotifyResult::Fenced) {
    return;
  }
  Serial.println("BLE Ride Delivery: acknowledgement queue failed; the loop "
                 "task resends it");
  const uint8_t commandClass = static_cast<uint8_t>(acknowledgement.type);
  const uint32_t now = millis();
  portENTER_CRITICAL(&pendingRideAcknowledgementMux);
  std::memcpy(pendingRideAcknowledgement.payload, payload, length);
  pendingRideAcknowledgement.authorization = authorization;
  pendingRideAcknowledgement.recipient = recipient;
  pendingRideAcknowledgement.commandClass = commandClass;
  pendingRideAcknowledgement.attempts = 0;
  pendingRideAcknowledgement.pendingSince = now;
  pendingRideAcknowledgement.pending = true;
  portEXIT_CRITICAL(&pendingRideAcknowledgementMux);
  recordRideAcknowledgementResend("queue_failed", commandClass,
                                  acknowledgement.leaseGeneration, 0);
  ui_scheduler::notify(ui_scheduler::WakeReason::Ble);
}

// Loop task: the ownership lock may be waited for here.
static void resendPendingRideAcknowledgement() {
  PendingRideAcknowledgement copy;
  portENTER_CRITICAL(&pendingRideAcknowledgementMux);
  copy = pendingRideAcknowledgement;
  portEXIT_CRITICAL(&pendingRideAcknowledgementMux);
  if (!copy.pending)
    return;
  // The host drain wakes the loop. Polling a full FIFO must not consume
  // all three attempts before that task has a chance to run.
  const bool expired =
      static_cast<uint32_t>(millis() - copy.pendingSince) >=
      kRideAcknowledgementWaitMs;
  auto result = AuthenticatedNotifyResult::Unavailable;
  uint8_t attempts = copy.attempts;
  if (!expired) {
    const Link recipientLink = lookupLink(copy.recipient.link);
    const bool stillAuthorizedWriter =
        recipientLink.owns(copy.recipient) && recipientLink.signedIn() &&
        recipientLink.writer &&
        copy.authorization.sessionGeneration ==
            ridePayloadGeneration.load(std::memory_order_acquire);
    if (!stillAuthorizedWriter) {
      result = AuthenticatedNotifyResult::Fenced;
    } else {
      if (deferredNotificationAvailableCapacity(recipientLink,
                                                NotificationKind::Control) == 0)
        return;
      result = notifyAuthenticatedPayloadResult(
          mapTransferStatusCharacteristic,
          device_ownership::AuthenticatedChannel::Navigation, copy.payload,
          sizeof(copy.payload), copy.authorization, NotificationKind::Control,
          copy.recipient);
      ++attempts;
    }
  }
  const bool finished = expired || result != AuthenticatedNotifyResult::Unavailable ||
                        attempts >= kRideAcknowledgementResends;
  bool current = false;
  portENTER_CRITICAL(&pendingRideAcknowledgementMux);
  // A newer failure replaced the slot meanwhile: leave that one alone.
  current = pendingRideAcknowledgement.pending &&
            pendingRideAcknowledgement.pendingSince == copy.pendingSince &&
            pendingRideAcknowledgement.recipient == copy.recipient &&
            pendingRideAcknowledgement.authorization.sessionGeneration ==
                copy.authorization.sessionGeneration &&
            pendingRideAcknowledgement.authorization.leaseGeneration ==
                copy.authorization.leaseGeneration &&
            std::memcmp(pendingRideAcknowledgement.payload, copy.payload,
                        sizeof(copy.payload)) == 0;
  if (current) {
    if (finished)
      pendingRideAcknowledgement.pending = false;
    else
      pendingRideAcknowledgement.attempts = attempts;
  }
  portEXIT_CRITICAL(&pendingRideAcknowledgementMux);
  if (current && finished) {
    recordRideAcknowledgementResend(
        expired                                       ? "expired"
        : result == AuthenticatedNotifyResult::Queued ? "resent"
        : result == AuthenticatedNotifyResult::Fenced ? "fenced"
                                                      : "dropped",
        copy.commandClass, copy.authorization.leaseGeneration, attempts);
  }
}
// END deferred ride acknowledgement

static void emitRideDeliveryAcknowledgement(
    const ride_delivery_protocol::CommandMember &member,
    ride_delivery_protocol::TrackingResult tracking,
    const ride_delivery_protocol::Acknowledgement &acknowledgement) {
  if (tracking != ride_delivery_protocol::TrackingResult::Complete &&
      tracking != ride_delivery_protocol::TrackingResult::DuplicateComplete &&
      tracking != ride_delivery_protocol::TrackingResult::Immediate) {
    return;
  }
  char fields[160] = {};
  snprintf(fields, sizeof(fields),
           "{\"commandClass\":%u,\"result\":\"%u\",\"members\":%u,"
           "\"leaseGeneration\":%lu,\"outcome\":\"%s\"}",
           static_cast<unsigned>(acknowledgement.type),
           static_cast<unsigned>(acknowledgement.result),
           static_cast<unsigned>(member.memberCount),
           static_cast<unsigned long>(acknowledgement.leaseGeneration),
           tracking == ride_delivery_protocol::TrackingResult::Complete
               ? "applied"
           : tracking ==
                     ride_delivery_protocol::TrackingResult::DuplicateComplete
               ? "duplicate"
               : "rejected");
  (void)ride_diagnostics::record(
      acknowledgement.result == ride_delivery_protocol::Result::Success ||
              acknowledgement.result == ride_delivery_protocol::Result::Stale
          ? ride_diagnostics::Level::Info
          : ride_diagnostics::Level::Warning,
      "ble", "ride_command_acknowledged", fields);
  notifyRideDeliveryAcknowledgement(acknowledgement);
}

static bool admitRideDeliveryMember(
    const ride_delivery_protocol::CommandMember &member,
    uint32_t &admittedLeaseGeneration) {
  admittedLeaseGeneration = currentAuthoritativeRideLeaseGeneration();
  if (!ride_delivery_protocol::leaseMatches(
          admittedLeaseGeneration,
          rideDeliveryLeaseGenerationSnapshot.load(
              std::memory_order_acquire))) {
    return false;
  }

  ride_delivery_protocol::Acknowledgement acknowledgement{};
  portENTER_CRITICAL(&rideDeliveryTrackerMux);
  const ride_delivery_protocol::TrackingResult tracking =
      rideDeliveryTracker.admit(member, admittedLeaseGeneration,
                                acknowledgement);
  portEXIT_CRITICAL(&rideDeliveryTrackerMux);
  emitRideDeliveryAcknowledgement(member, tracking, acknowledgement);
  return tracking == ride_delivery_protocol::TrackingResult::Admitted;
}

static void noteRideDeliveryMember(
    const ride_delivery_protocol::CommandMember &member,
    ride_delivery_protocol::Result result,
    uint32_t expectedLeaseGeneration) {
  ride_delivery_protocol::Acknowledgement acknowledgement{};
  ride_delivery_protocol::TrackingResult tracking =
      ride_delivery_protocol::TrackingResult::Rejected;
  const uint32_t leaseGeneration =
      currentAuthoritativeRideLeaseGeneration(portMAX_DELAY);
  portENTER_CRITICAL(&rideDeliveryTrackerMux);
  if (ride_delivery_protocol::leaseMatches(
          expectedLeaseGeneration == 0 ? leaseGeneration
                                       : expectedLeaseGeneration,
          leaseGeneration)) {
    tracking = rideDeliveryTracker.note(member, result, leaseGeneration,
                                        acknowledgement);
  }
  portEXIT_CRITICAL(&rideDeliveryTrackerMux);
  emitRideDeliveryAcknowledgement(member, tracking, acknowledgement);
}

enum class RideDeliveryDecodeResult : uint8_t {
  NotWrapped,
  Decoded,
  Rejected,
};

static RideDeliveryDecodeResult decodeRideDeliveryPayload(
    const std::string &value, ride_delivery_protocol::CommandType expectedType,
    ride_delivery_protocol::CommandMember &member) {
  if (value.size() < 4 || std::memcmp(value.data(),
                                     ride_delivery_protocol::COMMAND_PREFIX,
                                     4) != 0)
    return RideDeliveryDecodeResult::NotWrapped;
  if (writerLink().clientVersion <
          device_capabilities_protocol::RIDE_DELIVERY_ACK_CLIENT_VERSION ||
      !ride_delivery_protocol::decodeCommand(
          reinterpret_cast<const uint8_t *>(value.data()), value.size(),
          member) ||
      member.type != expectedType) {
    Serial.println("BLE Ride Delivery: rejected malformed command envelope");
    return RideDeliveryDecodeResult::Rejected;
  }
  return RideDeliveryDecodeResult::Decoded;
}

bool BLENavigationServer::notifyRideAutomationFrame(
    const uint8_t *data, size_t length,
    ride_command_admission::Authorization expected) {
  if (data == nullptr || length != ride_automation_protocol::FRAME_SIZE)
    return false;
  Link writer = writerLink();
  if (!writer.signedIn()) {
    // A new board-initiated start prompt is allowed while idle. Replies to a
    // previous writer are never retargeted, even in the middle of handoff.
    if (expected.sessionGeneration ||
        currentRequestSessionRole() != scoped_watch_payload_policy::RequestSessionRole::Owner)
      return false;
    writer = ownerLink();
  }
  if (!writer.signedIn()) return false;
  const uint16_t subscriptions = writer.subscriptions;
  const auto channel = ride_command_admission::notificationChannel(
      subscriptions & kAutomationSubscription,
      subscriptions & kNavigationSubscription,
      writer.mtu, length);
  if (channel == ride_command_admission::NotificationChannel::None)
    return false;
  if (channel == ride_command_admission::NotificationChannel::Native)
    return notifyAuthenticatedPayload(
        pRideAutomationCharacteristic,
        device_ownership::AuthenticatedChannel::RideAutomation, data, length,
        "ride automation", expected, NotificationKind::Control, writer.recipient());
  uint8_t fallback[ride_automation_protocol::FALLBACK_PREFIX_SIZE +
                   ride_automation_protocol::FRAME_SIZE]{};
  std::memcpy(fallback, ride_automation_protocol::FALLBACK_PREFIX,
              ride_automation_protocol::FALLBACK_PREFIX_SIZE);
  std::memcpy(fallback + ride_automation_protocol::FALLBACK_PREFIX_SIZE, data,
              length);
  return notifyAuthenticatedPayload(mapTransferStatusCharacteristic,
      device_ownership::AuthenticatedChannel::Navigation, fallback,
      sizeof(fallback), "ride automation fallback", expected, NotificationKind::Control, writer.recipient());
}

static void logAuthPayloadPreview(const std::string &value) {
  char ascii[49];
  char hex[97];
  size_t previewLen = std::min(value.length(), (size_t)48);

  for (size_t i = 0; i < previewLen; i++) {
    uint8_t byte = (uint8_t)value[i];
    ascii[i] = (byte >= 0x20 && byte <= 0x7E) ? (char)byte : '.';
    snprintf(hex + (i * 2), sizeof(hex) - (i * 2), "%02X", byte);
  }

  ascii[previewLen] = '\0';
  hex[previewLen * 2] = '\0';
  Serial.printf("BLE: Auth payload preview len=%u ascii='%s' hex=%s\n",
                (unsigned)value.length(), ascii, hex);
}

static void scheduleLinkPolicy();
static void publishMedia();
static std::atomic<bool> forgetMusicPending{false};
static std::atomic<bool> disableMusicPending{false};
static std::atomic<bool> pairingWindowOpen{false};

// Host task only. Lock-free so publishMedia() can run under deviceOwnershipMutex.
static void syncMusicBondInvalidation() {
  if (forgetMusicPending.exchange(false, std::memory_order_acq_rel)) {
    disableMusicPending.store(false, std::memory_order_release);
    music_bond::forget();
  } else if (disableMusicPending.exchange(false, std::memory_order_acq_rel) ||
             !ownershipStateValidSnapshot.load(std::memory_order_acquire)) {
    music_bond::disable();
  }
}
static Recipient pairRequest;
static portMUX_TYPE pairRequestMux = portMUX_INITIALIZER_UNLOCKED;

static void requestMusicPairing() {
  const auto owner = ownerLink();
  if (!owner.signedIn()) return;
  portENTER_CRITICAL(&pairRequestMux);
  pairRequest = owner.recipient();
  portEXIT_CRITICAL(&pairRequestMux);
  scheduleLinkPolicy();
}

static bool ownerOperationBusy() {
  return firmware_maintenance::active() || ownershipRestartRequested.load() ||
         screenCommitPending.load() || pendingTransferControl.transitionPending() ||
         transferControlApplying.load() || mapStorageWork.entering() ||
         deviceTransferHttp.isSessionEnabled() || deviceTransferHttp.bleLinkGraceActive() ||
         mapTransferHttp.activationSnapshot().running ||
         diagnosticsSessionStartInProgress.load() ||
         apple_media::linkState() == apple_media::LinkState::Pairing;
}

// Host task only. An active bond can carry media even with no app session.
// A retiring or legacy bond proves encryption for the erase check but carries
// no media.
static void publishMedia() {
  if (!BICINO_TWO_LINK) return;
  syncMusicBondInvalidation();
  const auto owner = ownerLink();
  music_bond::expire(owner);
  const bool ownershipValid =
      ownershipStateValidSnapshot.load(std::memory_order_acquire);
  const bool active = ownershipValid &&
                      music_bond::state() == music_bond::State::Active &&
                      !firmware_maintenance::active();
  Link media;
  withLinkRegistry(portMAX_DELAY, [&](Registry &r) {
    for (const Link &s : r.slots()) {
      if (!s.connected) continue;
      const bool use = active && s.bondProven && s.encrypted && !s.closing;
      if (use != s.media) r.security(s, s.encrypted, use);
    }
    media = r.media();
  });
  pairingWindowOpen.store(music_bond::pairing());
  const bool pairable = ownershipValid && !firmware_maintenance::active() &&
      owner.signedIn() &&
      owner.clientVersion >= device_capabilities_protocol::TWO_LINK_CLIENT_VERSION &&
      music_bond::canPair(owner);
  apple_media::updateLinks(media, pairable, music_bond::pairing());
}

static void applyMediaProof(const Link &link, music_bond::Proof proof) {
  const bool proven = proof == music_bond::Proof::Restored;
  const bool legacy = proof == music_bond::Proof::LegacyRestored;
  Link replace;
  withLinkRegistry(portMAX_DELAY, [&](Registry &r) {
    const auto existing = r.find(link);
    if (!existing.connected) return;
    for (const auto &slot : r.slots()) {
      if (slot.connected && slot != link && proven &&
          (slot.bondProven || slot.legacyBond)) {
        replace = slot;
        r.update(slot, [](Link &s) {
          s.media = false;
          s.bondProven = false;
          s.legacyBond = false;
        });
      }
    }
    const bool hadMedia = existing.bondProven || existing.media;
    r.update(link, [&](Link &slot) {
      slot.peerKey = link.peerKey;
      slot.encrypted = link.encrypted;
      slot.bondProven = proven;
      slot.legacyBond = legacy;
      if (!proven) slot.media = false;
    });
    if (!proven && hadMedia) r.restartWindow(link, millis());
  });
  if (replace.connected)
    requestOwnershipDisconnect(replace, ble_disconnect_diagnostics::LocalCause::OwnershipLost);
  if (link.encrypted && !proven && !legacy)
    requestOwnershipDisconnect(link, ble_disconnect_diagnostics::LocalCause::OwnershipLost);
  publishMedia();
  advertisingChanged.store(true);
  ui_scheduler::notify(ui_scheduler::WakeReason::Ble);
}

static void acceptMediaProof(const Link &link, bool accepted) {
  applyMediaProof(link, accepted ? music_bond::Proof::Restored
                                 : (link.encrypted ? music_bond::Proof::Reject
                                                   : music_bond::Proof::None));
}

static bool readValidatedMusicOwner(music_bond::Owner &out) {
  out = {};
  if (!deviceOwnershipReady ||
      !takeOwnershipMutex(pdMS_TO_TICKS(100), "music_bond_owner"))
    return false;
  const bool valid = deviceOwnership.validOwnerState(out);
  xSemaphoreGive(deviceOwnershipMutex);
  return valid;
}

static void updateLinkSecurity(ble_gap_event *event) {
  if (!event || event->type != BLE_GAP_EVENT_ENC_CHANGE) return;
  auto link = callbackLink(event->enc_change.conn_handle);
  if (!link.connected) return;
  ble_gap_conn_desc desc{};
  if (ble_gap_conn_find(link.handle, &desc)) return;
  link.encrypted = event->enc_change.status == 0 && desc.sec_state.encrypted;
  link.peerKey = peerKey(desc.peer_id_addr);
  if (!BICINO_TWO_LINK) {
    withLinkRegistry(portMAX_DELAY, [&](Registry &r) {
      r.security(link, link.encrypted, false);
    });
    return;
  }
  syncMusicBondInvalidation();
  const auto proof = music_bond::observe(
      link, link.encrypted, link.peerKey,
      ownershipStateValidSnapshot.load(std::memory_order_acquire));
  if (proof == music_bond::Proof::AwaitKeys) return;
  applyMediaProof(link, proof);
}

static void serviceMediaPolicy() {
  if (!BICINO_TWO_LINK) return;
  syncMusicBondInvalidation();
  portENTER_CRITICAL(&pairRequestMux);
  const auto request = pairRequest;
  pairRequest = {};
  portEXIT_CRITICAL(&pairRequestMux);
  if (request.link.valid() && !ownerOperationBusy() &&
      takeOwnershipMutex(pdMS_TO_TICKS(100), "music_pair")) {
    const auto owner = ownerLink();
    music_bond::Owner validatedOwner{};
    const bool permitted = owner.owns(request) &&
        owner.clientVersion >= device_capabilities_protocol::TWO_LINK_CLIENT_VERSION &&
        deviceOwnership.isOwnerSession(owner) &&
        deviceOwnership.validOwnerState(validatedOwner) &&
        validatedOwner != music_bond::Owner{} &&
        !deviceOwnership.watchLeads(millis());
    if (!permitted && owner.owns(request) && deviceOwnership.watchLeads(millis()))
      sendProtectedAuthLocked(owner, "ERROR|ride_active");
    xSemaphoreGive(deviceOwnershipMutex);
    if (permitted) (void)music_bond::request(owner, false);
  }
  publishMedia();
}

static std::string ownerLinkCommand(const Link &source, const std::string &command,
                                    uint32_t now, bool watchLeads) {
  using music_bond::Action;
  using music_bond::State;
  const bool status = command.compare(0, 12, "LINK_STATUS|") == 0;
  const bool lifecycle = command == "BOND_RETIRE" || command == "BOND_CANCEL" ||
                         command == "BOND_ERASE";
  if (!status && !lifecycle) return {};
  // An echoed request ID separates fresh prepare reads from startup reads.
  if (status && (command.size() <= 12 || command.size() > 28 ||
      command.find_first_not_of("0123456789abcdef", 12) != std::string::npos))
    return "ERROR|bad_request";
  bool anyEncrypted = false;
  bool sourceEncrypted = false;
  bool couldAdmit = false;
  withLinkRegistry(portMAX_DELAY, [&](const Registry &r) {
    for (const auto &s : r.slots()) {
      const bool enc =
          s.connected && s.encrypted && (s.bondProven || s.legacyBond);
      anyEncrypted |= enc;
      if (s == source) sourceEncrypted = enc;
    }
    couldAdmit = twoLinkAvailable.load() &&
        (r.count() < ble_link_snapshot::kMaxLinks || r.byRole(LinkRole::Watch).connected);
  });
  if (lifecycle) {
    if (!BICINO_TWO_LINK || firmware_maintenance::active() ||
        source.clientVersion < device_capabilities_protocol::TWO_LINK_CLIENT_VERSION)
      return "ERROR|unsupported";
    if (watchLeads) return "ERROR|ride_active";
    const auto action = command == "BOND_RETIRE" ? Action::Retire :
        command == "BOND_CANCEL" ? Action::Cancel : Action::Erase;
    const auto result = music_bond::change(action, anyEncrypted);
    if (result == music_bond::Result::Encrypted) return "ERROR|bond_encrypted";
    if (result != music_bond::Result::Ok) return "ERROR|bond_change_failed";
    publishMedia();
  }
  const auto state = music_bond::state();
  const bool reportEncrypted = state != State::None && anyEncrypted;
  const char *name = state == State::None ? "none" :
      (state == State::Retiring || state == State::LegacyRetiring ||
       state == State::Erasing) ? "retiring" :
      sourceEncrypted ? "encrypted" : "stored";
  if (status && couldAdmit && command.size() > 13 && command[12] == 'f')
    fastRecoveryStartedMs.store(now ? now : 1);
  return std::string("LINK_STATUS|") + (status ? command.substr(12) : "bond") +
         (couldAdmit ? "|1|" : "|0|") + name + (reportEncrypted ? "|1" : "|0") +
         (watchLeads ? "|1" : "|0");
}

static void handleAuthPayload(const Link &source, const std::string &frame) {
  // Storage initialization failed. Never parse a command, open an ownership
  // session or fall back to the legacy shared key on this diagnostic link.
  if (!deviceOwnershipReady) {
    notifyAuthResponse(source, "ERROR|ownership_unavailable");
    return;
  }
  std::string value;
  bool signedInTakeover = false;
  if (!decodeOwnershipHandshake(source, frame, value, signedInTakeover)) {
    return;
  }
  if (value.length() == 2 &&
      (((uint8_t)value[0] == 0x01 && (uint8_t)value[1] == 0x00) ||
       ((uint8_t)value[0] == 0x00 && (uint8_t)value[1] == 0x00))) {
    return;
  }

  if (value.length() > 256) {
    Serial.println("BLE: Rejected auth payload: too large");
    logAuthPayloadPreview(value);
    return;
  }

  if (deviceOwnershipReady) {
    device_ownership::CommandResult ownershipResult;
    if (!takeOwnershipMutex(pdMS_TO_TICKS(250), "auth_command")) return;
    if (!lookupLink(source).owns(source.recipient()) ||
        source.session != deviceOwnership.sessionId(source)) {
      xSemaphoreGive(deviceOwnershipMutex);
      return;
    }
    using device_ownership::Event;
    const auto now = millis();
    const auto priorOwner = ownerLink();
    device_ownership::OwnerId priorValidOwner{};
    const bool wasOwnershipValid =
        deviceOwnership.validOwnerState(priorValidOwner);
    const bool protectedCommand = source.signedIn() && !signedInTakeover;
    // Capability and lifecycle requests are authenticated with the very same
    // S2 frame path as other commands. A plaintext INFO cannot reach them.
    if (protectedCommand && deviceOwnership.isOwnerSession(source) &&
        BICINO_EXPLICIT_LEASE) {
      ownershipResult.response = ownerLinkCommand(
          source, value, now, deviceOwnership.watchLeads(now));
      ownershipResult.matched = !ownershipResult.response.empty();
    }
    if (!ownershipResult.matched) {
      const bool busy = deviceOwnership.isWatchRideSession(source) &&
                        ownerOperationBusy();
      ownershipResult = deviceOwnership.handle(value, now, source, busy);
    }
    const auto event = ownershipResult.event;
    const bool deregistered = event == Event::Unpaired;
    const bool holdForReceipt = deregistered || ownershipResult.receiptQueued;
    device_ownership::OwnerId validOwner{};
    const bool ownershipValid = deviceOwnership.validOwnerState(validOwner);
    if (ownershipResult.response == "LEASE_OK")
      rideLeaseRenewedAtMs.store(now ? now : 1, std::memory_order_release);
    if (event == Event::Paired)
      withLinkRegistry(portMAX_DELAY, [&](Registry &r) { r.restartWindow(source, now); });
    publishSessionsLocked(now, deregistered, holdForReceipt);
    const auto changed = publishWriterLocked(now, event == Event::LeaseReleased);
    const auto current = lookupLink(source);
    const auto nextOwner = ownerLink();
    if (!ownershipResult.response.empty() && !holdForReceipt) {
      const auto &answer = ownershipResult.response;
      if (protectedCommand) {
        // GET_NAME returns its own sealed result. Never send an unsealed
        // fallback when a command cleared its own session.
        if (current.owns(source.recipient())) {
          if (answer.compare(0, 2, "R2") == 0)
            notifyAuthResponse(current, answer);
          else
            sendProtectedAuthLocked(current, answer);
        }
      } else {
        notifyAuthResponse(current, answer);
      }
    }
    xSemaphoreGive(deviceOwnershipMutex);

    writerChanged(changed);
    if (priorOwner.session != nextOwner.session) {
      if (priorOwner.signedIn())
        endOwnerTransport(!nextOwner.signedIn());
      resetOwnerCapabilities();
    }
    if (!ownershipValid && !deregistered) {
      music_bond::disable();
      publishMedia();
      if (wasOwnershipValid) {
        ownershipAdvertisingDirty = true;
        scheduleLinkPolicy();
      }
    }
    if (ownership_ui_dispatch_policy::dispatchMatchedCommand(
            ownershipResult.matched, event, [&](Event update) {
              switch (update) {
              case Event::PairingStarted:
                ownershipPairingActiveSnapshot = true;
                break;
              case Event::Paired:
                ownershipPairingActiveSnapshot = false;
                ownershipAdvertisingDirty = true;
                break;
              case Event::Authenticated:
                completeBleSessionAuthentication(current);
                break;
              case Event::Renamed:
                ownershipAdvertisingDirty = true;
                break;
              case Event::Unpaired:
                music_bond::forget();
                publishMedia();
                ownershipAdvertisingDirty = true;
                ownershipRestartRequestedMs.store(millis());
                ownershipRestartRequested.store(true);
                break;
              case Event::SessionEnded:
              case Event::LeaseReleased:
              case Event::WatchControllerStaged:
              case Event::WatchControllerCommitted:
              case Event::WatchControllerRevoked:
              case Event::None:
                break;
              }
            }, [] { queueOwnershipUiUpdate(); })) return;
    if (signedInTakeover || protectedCommand) return;
  }

  char payload[257];
  memcpy(payload, value.data(), value.length());
  payload[value.length()] = '\0';

  char *command = strtok(payload, "|");
  char *nonce = strtok(nullptr, "|");
  char *proof = strtok(nullptr, "|");
  char *extra = strtok(nullptr, "|");

  if (command == nullptr || nonce == nullptr || extra != nullptr ||
      !isHexNonce(nonce)) {
    Serial.println("BLE: Rejected auth payload: invalid format");
    logAuthPayloadPreview(value);
    return;
  }

  bool legacyAllowed = false;
  bool claimed = true;
  std::string stableDeviceId;
  if (deviceOwnershipReady && deviceOwnershipMutex != nullptr &&
      xSemaphoreTake(deviceOwnershipMutex, pdMS_TO_TICKS(100)) == pdTRUE) {
    legacyAllowed = deviceOwnership.allowsLegacyAuthentication();
    claimed = deviceOwnership.isClaimed();
    stableDeviceId = deviceOwnership.deviceIdHex();
    xSemaphoreGive(deviceOwnershipMutex);
  }
  if (!legacyAllowed) {
    const std::string response = (claimed ? "OWNED|" : "ERROR|") + stableDeviceId;
    notifyAuthResponse(source, response);
    Serial.println("BLE: Rejected legacy shared-key authentication");
    return;
  }

  if (strcmp(command, "HELLO") == 0 && proof == nullptr) {
    char message[48];
    char mac[65];
    char response[112];
    bleSessionAuthenticated = false;
    clearAuthenticatedBleGpsRideObservation();
    social_riders::reset();
    bleSessionSupportsGroupRiders.store(false, std::memory_order_release);
    route_elevation_runtime::reset();
    bleSessionSupportsRouteElevation.store(false, std::memory_order_release);
    resetRouteReferenceTrackSession();
    bleSessionUsesIndependentMapProfiles = false;
    bleSessionSupportsStreetLabels = false;
    bleSessionSupports3DBuildings = false;
    bleSessionSupportsMapNavigationOrientation = false;
    bleSessionSupportsExplicitInvalidGpsHeading.store(false,
                                                      std::memory_order_release);
    bleSessionSupportsRendererDiagnostics.store(false,
                                                std::memory_order_release);
    bleSessionSupportsRendererBenchmarkSample.store(
        false, std::memory_order_release);
    bleSessionSupportsRideDiagnostics.store(false,
                                            std::memory_order_release);
    bleSessionSupportsWorkoutZones.store(false, std::memory_order_release);
    bleSessionSupportsRideDeliveryAck.store(false,
                                             std::memory_order_release);
#if defined(FIRMWARE_DIAGNOSTICS) && FIRMWARE_DIAGNOSTICS
    bleSessionSupportsWorldRadio.store(false,
                                       std::memory_order_release);
#endif
#if defined(FIRMWARE_DIAGNOSTICS) && FIRMWARE_DIAGNOSTICS
    world_radio_runtime::reset();
#endif
    rideDeliveryLeaseGenerationSnapshot.store(0,
                                               std::memory_order_release);
    resetRideSessionGeneration();
    resetRideDeliveryTracking();
    lastRendererMetricsRequestMs.store(0, std::memory_order_release);
    lastRendererWindowRequestMs.store(0, std::memory_order_release);
    lastRendererWindowRequestProfile.store(
        renderer_diagnostics_ble_protocol::CURRENT_PROFILE,
        std::memory_order_release);
    clearRendererWindowRequest();
    phoneBatteryLevelPercent = -1;
    phoneBatteryCharging = false;
    snprintf(message, sizeof(message), "server|%s", nonce);
    if (!hmacSha256Hex(message, mac, sizeof(mac))) {
      Serial.println("BLE: Failed to compute auth response");
      return;
    }

    strncpy(pendingAuthNonce, nonce, sizeof(pendingAuthNonce));
    pendingAuthNonce[sizeof(pendingAuthNonce) - 1] = '\0';
    snprintf(response, sizeof(response), "SERVER|%s|%s", nonce, mac);
    notifyAuthResponse(source, response);
    bleDebugStats.updateWith([](BLEDebugStats &stats) {
      ++stats.authChallengeCount;
      stats.lastAuthChallengeMs = millis();
    });
    Serial.println("BLE: Auth challenge answered");
    return;
  }

  if (strcmp(command, "CLIENT") == 0 && proof != nullptr) {
    char message[48];
    char expected[65];
    if (!constantTimeEquals(nonce, pendingAuthNonce)) {
      Serial.println("BLE: Rejected auth proof: nonce mismatch");
      return;
    }

    snprintf(message, sizeof(message), "client|%s", nonce);
    if (!hmacSha256Hex(message, expected, sizeof(expected))) {
      Serial.println("BLE: Failed to compute client auth proof");
      return;
    }

    if (!constantTimeEquals(proof, expected)) {
      Serial.println("BLE: Rejected auth proof: invalid MAC");
      return;
    }

    completeBleSessionAuthentication(source);
    pendingAuthNonce[0] = '\0';
    char response[40];
    snprintf(response, sizeof(response), "OK|%s", nonce);
    notifyAuthResponse(source, response);
    Serial.println("BLE: Session authenticated");
    return;
  }

  Serial.println("BLE: Rejected auth payload: unknown command");
  logAuthPayloadPreview(value);
}

static bool hasPrefix(const std::string &value, const char *prefix) {
  return value.length() >= 4 && memcmp(value.data(), prefix, 4) == 0;
}

static std::string trimAscii(const std::string &value) {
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

static void handleSoundPlaybackRequest(
    const waveshare_board::speaker::PlaybackRequest &request,
    const char *source) {
  if (!waveshare_board::speaker::isSupported(request.sound)) {
    Serial.printf("BLE Sound: sound ID %u is unavailable on this hardware\n",
                  static_cast<unsigned>(request.sound));
    return;
  }

  if (!waveshare_board::speaker::requestPlay(request.sound,
                                             request.volumePercent)) {
    Serial.printf("BLE Sound: failed to queue sound ID %u\n",
                  static_cast<unsigned>(request.sound));
    return;
  }

  Serial.printf("BLE Sound: queued sound ID %u at %u%% from %s\n",
                static_cast<unsigned>(request.sound), request.volumePercent,
                source == nullptr ? "unknown" : source);
}

static bool handleSoundPlayCommand(const std::string &value,
                                   const char *authLabel,
                                   const char *source) {
  waveshare_board::speaker::PlaybackRequest request{};
  const auto result = waveshare_board::speaker::classifyPlayCommand(
      reinterpret_cast<const uint8_t *>(value.data()), value.length(),
      bleSessionAuthenticated.load(), request);
  if (result == waveshare_board::speaker::PlayCommandResult::NotMatched) {
    return false;
  }
  if (result == waveshare_board::speaker::PlayCommandResult::RejectedUnauthenticated) {
    requireAuthenticated(authLabel);
    return true;
  }
  if (result == waveshare_board::speaker::PlayCommandResult::RejectedMalformed) {
    Serial.printf("BLE Sound: rejected %s payload\n",
                  source == nullptr ? "unknown" : source);
    return true;
  }
  handleSoundPlaybackRequest(request, source);
  return true;
}

static void notifyPowerButtonHonkStatus(
    NimBLECharacteristic *pChar,
    const waveshare_board::speaker::PowerButtonHonkCommand &command,
    bool applied);

static bool handlePowerButtonHonkCommand(const std::string &value,
                                         const char *authLabel,
                                         const char *source,
                                         NimBLECharacteristic *statusChar) {
  waveshare_board::speaker::PowerButtonHonkCommand command{};
  const auto result =
      waveshare_board::speaker::classifyPowerButtonHonkCommand(
          reinterpret_cast<const uint8_t *>(value.data()), value.length(),
          bleSessionAuthenticated.load(), command);
  if (result == waveshare_board::speaker::PlayCommandResult::NotMatched) {
    return false;
  }
  if (result ==
      waveshare_board::speaker::PlayCommandResult::RejectedUnauthenticated) {
    requireAuthenticated(authLabel);
    return true;
  }
  if (result ==
      waveshare_board::speaker::PlayCommandResult::RejectedMalformed) {
    Serial.printf("BLE Sound: rejected PWR honk payload from %s\n",
                  source == nullptr ? "unknown" : source);
    return true;
  }
  const bool applied =
      waveshare_board::speaker::configurePowerButtonHonk(command.config);
  notifyPowerButtonHonkStatus(statusChar, command, applied);
  if (!applied) {
    Serial.printf("BLE Sound: failed to configure PWR honk from %s\n",
                  source == nullptr ? "unknown" : source);
    return true;
  }
  Serial.printf("BLE Sound: configured PWR honk enabled=%d sound=%u volume=%u "
                "from %s\n",
                command.config.enabled ? 1 : 0,
                static_cast<unsigned>(command.config.sound),
                command.config.volumePercent,
                source == nullptr ? "unknown" : source);
  return true;
}

struct ActivePresentationCache {
  bool available = false;
  std::string mapId;
  std::string sessionId;
  std::string root;
  std::string manifestReceipt;
  std::string signedManifestReceipt;
  map_transfer::MapPresentationMetadata presentation;
  map_transfer::MapPresentationRevision revision;

  bool matches(
      const map_transfer::ActiveMapSelection &selection,
      const map_transfer::MapPresentationRevision &sourceRevision) const {
    return available && mapId == selection.mapId &&
           sessionId == selection.sessionId && root == selection.root &&
           manifestReceipt == selection.manifestReceipt &&
           signedManifestReceipt == selection.signedManifestReceipt &&
           revision == sourceRevision;
  }

  void clear() {
    available = false;
    mapId.clear();
    sessionId.clear();
    root.clear();
    manifestReceipt.clear();
    signedManifestReceipt.clear();
    presentation = map_transfer::MapPresentationMetadata();
    revision = map_transfer::MapPresentationRevision();
  }

  void store(const map_transfer::ActiveMapSelection &selection,
             const map_transfer::MapPresentationMetadata &value,
             const map_transfer::MapPresentationRevision &sourceRevision) {
    available = true;
    mapId = selection.mapId;
    sessionId = selection.sessionId;
    root = selection.root;
    manifestReceipt = selection.manifestReceipt;
    signedManifestReceipt = selection.signedManifestReceipt;
    presentation = value;
    revision = sourceRevision;
  }
};

struct ActiveMapStatusSnapshot {
  map_transfer::MapTransferInstaller::PresentationCursor cursor;
  bool streamSupported = false;
  bool available = false;
  std::string errorCode;
  map_transfer::ActiveMapSelection activeMap;
  map_transfer::MapPresentationMetadata presentation;
};

// The storage task constructs the snapshot. The UI only reads the published
// value while the mailbox guarantees that no new read has been submitted.
// Both objects carry non-zero defaults; as plain statics their whole
// initializer images would sit in .data. StartupConstructed keeps them in
// .bss, value-initialized during static initialization.
static StartupConstructed<ActivePresentationCache> activePresentationCacheStorage;
static StartupConstructed<ActiveMapStatusSnapshot> activeMapStatusSnapshotStorage;

__attribute__((noinline)) static const ActiveMapStatusSnapshot &
readActiveMapStatusSnapshot() {
  ActivePresentationCache &activePresentationCache = activePresentationCacheStorage.value;
  ActiveMapStatusSnapshot &snapshot = activeMapStatusSnapshotStorage.value;

  if (!storage.mapStorageAvailable()) {
    // Without a card there is no active map, and FFat is never searched for
    // one. The app shows the no-card state from "sdPresent".
    activePresentationCache.clear();
    snapshot.available = false;
    snapshot.errorCode = "active_missing";
    return snapshot;
  }
  map_transfer::MapTransferInstaller installer(storage.mapStorageRoot());
  map_transfer::ActiveMapSelection activeMap;
  map_transfer::InstallStatus activeStatus =
      installer.readActiveMap(activeMap);
  if (!activeStatus.ok) {
    activePresentationCache.clear();
    snapshot.available = false;
    snapshot.errorCode = activeStatus.code;
    return snapshot;
  }

  map_transfer::MapPresentationMetadata activePresentation;
  map_transfer::InstallStatus activePresentationStatus;
  map_transfer::MapPresentationRevision activePresentationRevision;
  const bool hasPresentationRevision =
      installer.readActiveMapPresentationRevision(
          activeMap, activePresentationRevision);
  if (hasPresentationRevision && activePresentationCache.matches(
                                     activeMap,
                                     activePresentationRevision)) {
    activePresentation = activePresentationCache.presentation;
    activePresentationStatus = {true, "ok", ""};
  } else {
    activePresentationCache.clear();
    const auto started = millis();
    activePresentationStatus = installer.resumeActiveMapPresentation(
        activeMap, activePresentation, snapshot.cursor, [started] {
          return millis() - started >= 250U || mapView.shouldYieldLibraryScan();
        });
    if (activePresentationStatus.ok) {
      // Validate both the active pointer and the generation that supplied
      // the bytes before installing a cache entry or publishing a response.
      map_transfer::MapPresentationRevision presentedRevision;
      if (!hasPresentationRevision ||
          !installer.readActiveMap(snapshot.activeMap).ok ||
          !installer.readActiveMapPresentationRevision(activeMap, presentedRevision) ||
          activeMap.mapId != snapshot.activeMap.mapId ||
          activeMap.sessionId != snapshot.activeMap.sessionId ||
          activeMap.root != snapshot.activeMap.root ||
          activeMap.manifestReceipt != snapshot.activeMap.manifestReceipt ||
          activeMap.signedManifestReceipt != snapshot.activeMap.signedManifestReceipt ||
          !(activePresentationRevision == presentedRevision)) {
        snapshot.available = false;
        snapshot.errorCode = "active_changed";
        return snapshot;
      }
      activePresentationCache.store(activeMap, activePresentation, presentedRevision);
    }
  }

  if (!activePresentationStatus.ok) {
    snapshot.available = false;
    snapshot.errorCode = activePresentationStatus.code;
    return snapshot;
  }

  snapshot.available = true;
  snapshot.errorCode.clear();
  snapshot.activeMap = activeMap;
  snapshot.presentation = activePresentation;
  return snapshot;
}

static void appendActiveMapPresentationStatus(
    std::string &body,
    const map_transfer::MapPresentationMetadata &activePresentation) {
  map_transfer_status_protocol::ActiveMapPresentation presentation;
  presentation.displayName = activePresentation.displayName;
  presentation.boundsE7 = activePresentation.boundsE7;
  presentation.hasBoundsE7 = activePresentation.hasBoundsE7;
  map_transfer_status_protocol::appendActiveMapPresentation(body,
                                                            presentation);
}

// Do not let link-time optimization merge this back into the filesystem phase.
__attribute__((noinline)) static std::string composeMapTransferStatusJson(
    const ActiveMapStatusSnapshot &activeMapStatus) {
  map_transfer::HttpTransferStatus transferStatus = mapTransferHttp.status();
  const map_transfer::ActiveMapSelection &activeMap =
      activeMapStatus.activeMap;
  const bool streamSupported = activeMapStatus.streamSupported;

  std::string body = std::string("{\"configured\":") +
                     (transferStatus.configured ? "true" : "false") +
                     ",\"enabled\":" +
                     (transferStatus.enabled ? "true" : "false") +
                     ",\"port\":" + std::to_string(transferStatus.port) +
                     ",\"firmwareVersion\":\"" +
                     status_json::escape(firmware_metadata::version()) +
                     "\",\"firmwareBuild\":" +
                     std::to_string(firmware_metadata::build()) +
                     ",\"firmwareGitSha\":\"" +
                     status_json::escape(firmware_metadata::gitSha()) + "\"" +
                     ",\"protocols\":" +
                     (streamSupported ? "[2]" : "[]") +
                     (streamSupported
                          ? ",\"streamFormatVersions\":[1],\"streamTrust\":" +
                                map_transfer::compiledMapStreamTrustCapabilitiesJson() +
                                ",\"mapReader\":" +
                                map_transfer::mapReaderCapabilitiesJson()
                          : "") +
                     ",\"sdPresent\":" +
                     (storage.getSdLoaded() ? "true" : "false") +
                     ",\"mapStateKnown\":" +
                     (mapView.hasPublishedMapFrame() ? "true" : "false") +
                     ",\"mapFound\":" +
                     (mapView.debugIsMapFound() ? "true" : "false") +
                     ",\"mapBlocks\":" +
                     std::to_string(mapView.debugCachedBlockCount());

  body += ",\"transferGeneration\":" +
          std::to_string(transferStatus.transferGeneration) +
          ",\"tls\":{\"identityVersion\":" +
          std::to_string(transferStatus.tlsIdentityVersion) +
          ",\"certificateSha256\":\"" +
          status_json::escape(transferStatus.tlsCertificateSha256) + "\"}" +
          ",\"capabilities\":{\"secureTransferV1\":" +
          (transferStatus.secureTransferV1 ? "true" : "false") +
          ",\"signedMapStreamV1\":" +
          (transferStatus.signedMapStreamV1 ? "true" : "false") +
          ",\"mapOperationsV1\":" + (mapTransferHttp.operationsSupported() ? "true" : "false") +
          ",\"legacyArchivePolicy\":\"" +
          status_json::escape(transferStatus.legacyArchivePolicy) + "\"}";

  if (!transferStatus.baseUrl.empty()) {
    body += ",\"baseUrl\":\"" + status_json::escape(transferStatus.baseUrl) + "\"";
  }

  if (!transferStatus.apSsid.empty()) {
    body += ",\"apSsid\":\"" + status_json::escape(transferStatus.apSsid) + "\"";
  }
  if (!transferStatus.networkTransport.empty()) {
    body += ",\"networkTransport\":\"" +
            status_json::escape(transferStatus.networkTransport) + "\"";
  }
  if (!transferStatus.networkSsid.empty()) {
    body += ",\"networkSsid\":\"" +
            status_json::escape(transferStatus.networkSsid) + "\"";
  }
  if (transferStatus.hotspotFallback) {
    body += ",\"hotspotFallback\":true";
  }
  if (!transferStatus.hotspotFallbackReason.empty()) {
    body += ",\"hotspotFallbackReason\":\"" +
            status_json::escape(transferStatus.hotspotFallbackReason) + "\"";
  }
  if (activeMapStatus.available) {
    body += ",\"activeMapId\":\"" + status_json::escape(activeMap.mapId) + "\"";
    body += ",\"activeRoot\":\"" + status_json::escape(activeMap.root) + "\"";
    if (!activeMap.sessionId.empty()) {
      body += ",\"activeSessionId\":\"" +
              status_json::escape(activeMap.sessionId) + "\"";
    }
    if (!activeMap.manifestReceipt.empty()) {
      body += ",\"activeManifestReceipt\":\"" +
              status_json::escape(activeMap.manifestReceipt) + "\"";
    }
    appendActiveMapPresentationStatus(body, activeMapStatus.presentation);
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
            "\"" + status_json::escape(activeMap.target.labelLanguages[index]) + "\"";
      }
      body += "]";
      map_transfer::appendRendererLayerStatus(body, activeMap.target,
          mapView.debugStreetLabelFontHealthy(), mapView.nearbyIndexHealthy());
      body += ",\"topographyProfileVersion\":" +
              std::to_string(activeMap.target.topographyProfileVersion) +
              ",\"topographyQualityMode\":\"" +
              status_json::escape(activeMap.target.topographyQualityMode) +
              "\",\"contourMinorIntervalM\":" +
              std::to_string(activeMap.target.contourMinorIntervalM) +
              ",\"contourIndexIntervalM\":" +
              std::to_string(activeMap.target.contourIndexIntervalM) +
              ",\"contourNoDataMillionths\":" +
              std::to_string(activeMap.target.contourNoDataMillionths) +
              ",\"containsContours\":" +
              (activeMap.target.contourRecordCount > 0 ? "true" : "false") +
              ",\"topographySourcePolicyReceiptPrefix\":\"" +
              status_json::escape(
                  activeMap.target.topographySourcePolicySha256.substr(0, 12)) +
              "\",\"topographySectionHealthy\":";
      body += (activeMap.target.formatVersion == 4 ||
               (activeMap.target.formatVersion == 5 &&
                activeMap.target.contoursIncluded)) &&
                      activeMap.target.topographyProfileVersion == 1
                  ? "true"
                  : "false";
    }
  } else {
    body += ",\"activeError\":{\"code\":\"" +
            status_json::escape(activeMapStatus.errorCode) +
            "\"}";
  }

  body += ",\"selectionHealth\":" + mapTransferHttp.selectionHealthJson();
  body += ",\"activation\":" + mapTransferHttp.activationStatusJson(true);
  const auto operation=mapTransferHttp.operationStatusJson();
  if (!operation.empty()) body += ",\"operation\":" + operation;

  if (!transferStatus.lastErrorCode.empty() &&
      !mapTransferHttp.activationHasError()) {
    body += ",\"lastError\":{\"code\":\"" +
            status_json::escape(transferStatus.lastErrorCode) + "\",\"sequence\":" +
            std::to_string(transferStatus.errorSequence) + "}";
  }

  body += "}";
  return body;
}

static std::string mapTransferStatusJson() {
  // The storage worker has handed the snapshot back to this UI pass.
  auto body = composeMapTransferStatusJson(activeMapStatusSnapshotStorage.value);
  body.pop_back();
  body += ",\"mapLibrary\":" + mapTransferHttp.mapLibraryJson(true) + "}";
  return body;
}

static std::atomic<bool> diagnosticsLiveRequested{false};
static std::atomic<uint32_t> diagnosticsLiveBoot{0};
static std::atomic<uint32_t> diagnosticsLiveAfter{0};
static std::atomic<uint32_t> diagnosticsLiveLastRequest{0};

static std::string genericTransferStatusJson() {
  device_transfer::HttpTransferStatus transferStatus =
      deviceTransferHttp.status();
  std::string body;
  // The full plaintext status stays on the Arduino task and is never passed
  // to a cache-disabling operation. Reserve beyond Arduino's 4096-byte
  // always-internal allocation ceiling, as the renderer status builder does,
  // so this retained response uses PSRAM instead of fragmenting DMA memory
  // while the internal operation owner admits first Wi-Fi startup.
  body.reserve(4096);
  body = "{\"configured\":";
  body += transferStatus.configured ? "true" : "false";
  status_json::appendBoolField(body, "enabled", transferStatus.enabled);
  status_json::appendUnsignedField(body, "port", transferStatus.port);
  status_json::appendStringField(body, "mode", transferStatus.mode);
  status_json::appendUnsignedField(body, "transferGeneration",
                          transferStatus.transferGeneration);
  status_json::appendUnsignedField(body, "statusRevision",
                          transferStatus.statusRevision);

  status_json::appendFieldPrefix(body, "tls");
  body += "{\"identityVersion\":";
  body += std::to_string(transferStatus.tlsIdentityVersion);
  status_json::appendStringField(body, "certificateSha256",
                        transferStatus.tlsCertificateSha256);
  body += "}";

#if PERSISTENT_RIDE_DIAGNOSTICS
  status_json::appendFieldPrefix(body, "diagnosticsPolicy");
  body += ride_diagnostics::capturePolicyJson();
  if (diagnosticsLiveRequested.exchange(false)) {
    std::string tail;
    if (ride_diagnostics::liveTailJson(diagnosticsLiveBoot.load(), diagnosticsLiveAfter.load(), tail)) {
      status_json::appendFieldPrefix(body, "diagnosticsLive");
      body += tail;
    }
  }
#endif

  status_json::appendFieldPrefix(body, "firmwareOperation");
  body += firmwareUpdateHttp.operationReceiptJson();

  status_json::appendFieldPrefix(body, "capabilities");
  body += "{\"secureTransferV1\":";
  body += transferStatus.secureTransferV1 ? "true" : "false";
  status_json::appendBoolField(body, "signedMapStreamV1",
                      transferStatus.signedMapStreamV1);
  status_json::appendBoolField(body, "mapOperationsV1", mapTransferHttp.operationsSupported());
  status_json::appendBoolField(body, "firmwareMaintenanceV1",
                      kFirmwareMaintenanceSupported);
  status_json::appendStringField(body, "legacyArchivePolicy",
                        transferStatus.legacyArchivePolicy);
  body += "}";

#ifdef WAVESHARE_EPAPER_397
  const epaper::Status panelStatus = epaper::status();
  body += ",\"display\":{\"kind\":\"epaper\",\"queued\":" +
      std::to_string(panelStatus.queued) + ",\"transmitted\":" +
      std::to_string(panelStatus.transmitted) + ",\"presented\":" +
      std::to_string(panelStatus.presented) + ",\"completedAtMs\":" +
      std::to_string(panelStatus.completedAtMs) + ",\"fullCount\":" +
      std::to_string(panelStatus.fullCount) + ",\"partialCount\":" +
      std::to_string(panelStatus.partialCount) + ",\"failures\":" +
      std::to_string(panelStatus.failures) + ",\"discarded\":" +
      std::to_string(panelStatus.discarded) + ",\"busy\":" +
      (panelStatus.busy ? "true" : "false") + ",\"fault\":" +
      (panelStatus.fault ? "true" : "false") + "}";
#endif
  if (transferStatus.pendingTlsIdentityVersion != 0 &&
      !transferStatus.pendingTlsCertificateSha256.empty()) {
    status_json::appendFieldPrefix(body, "pendingTls");
    body += "{\"identityVersion\":";
    body += std::to_string(transferStatus.pendingTlsIdentityVersion);
    status_json::appendStringField(body, "certificateSha256",
                          transferStatus.pendingTlsCertificateSha256);
    body += "}";
  }

  if (!transferStatus.baseUrl.empty())
    status_json::appendStringField(body, "baseUrl", transferStatus.baseUrl);
  if (!transferStatus.apSsid.empty())
    status_json::appendStringField(body, "apSsid", transferStatus.apSsid);
  if (!transferStatus.apPassphrase.empty()) {
    body += ",\"apPassphrase\":\"";
    body += status_json::escape(transferStatus.apPassphrase);
    body += "\"";
  }
  if (!transferStatus.networkTransport.empty()) {
    body += ",\"networkTransport\":\"";
    body += status_json::escape(transferStatus.networkTransport);
    body += "\"";
  }
  if (!transferStatus.networkSsid.empty()) {
    body += ",\"networkSsid\":\"";
    body += status_json::escape(transferStatus.networkSsid);
    body += "\"";
  }
  if (transferStatus.hotspotFallback)
    body += ",\"hotspotFallback\":true";
  if (!transferStatus.hotspotFallbackReason.empty()) {
    body += ",\"hotspotFallbackReason\":\"";
    body += status_json::escape(transferStatus.hotspotFallbackReason);
    body += "\"";
  }
  if (!transferStatus.sessionToken.empty())
    status_json::appendStringField(body, "sessionToken", transferStatus.sessionToken);
  if (!transferStatus.lastErrorCode.empty()) {
    status_json::appendFieldPrefix(body, "lastError");
    body += "{\"code\":\"";
    body += status_json::escape(transferStatus.lastErrorCode);
    body += "\"";
    status_json::appendStringField(body, "message", transferStatus.lastErrorMessage);
    status_json::appendUnsignedField(body, "sequence", transferStatus.errorSequence);
    body += "}";
  }
  if (!transferStatus.networkStart.ok()) {
    const auto &failure = transferStatus.networkStart;
    const auto appendMemory = [&body](const char *name,
                                      const device_transfer::NetworkMemorySnapshot &memory) {
      status_json::appendFieldPrefix(body, name);
      body += "{\"internalFree\":" + std::to_string(memory.internalFree);
      status_json::appendUnsignedField(body, "internalLargest", memory.internalLargest);
      status_json::appendUnsignedField(body, "dmaFree", memory.dmaFree);
      status_json::appendUnsignedField(body, "dmaLargest", memory.dmaLargest);
      body += "}";
    };
    status_json::appendFieldPrefix(body, "wifiStartFailure");
    body += "{\"step\":\"";
    body += device_transfer::networkStartCode(failure.failedStep);
    body += "\",\"espError\":" + std::to_string(failure.espError);
    appendMemory("before", failure.before);
    appendMemory("after", failure.after);
    body += "}";
  }
  if (transferStatus.networkStart.mode.attempted) {
    const auto appendMemory = [&body](const char *name,
                                      const device_transfer::NetworkMemorySnapshot &memory) {
      status_json::appendFieldPrefix(body, name);
      body += "{\"internalFree\":" + std::to_string(memory.internalFree);
      status_json::appendUnsignedField(body, "internalLargest", memory.internalLargest);
      status_json::appendUnsignedField(body, "dmaFree", memory.dmaFree);
      status_json::appendUnsignedField(body, "dmaLargest", memory.dmaLargest);
      body += "}";
    };
    const auto appendTransition = [&body, &appendMemory](
        const char *name, const device_transfer::NetworkTransitionMemory &phase) {
      if (!phase.attempted)
        return;
      status_json::appendFieldPrefix(body, name);
      body += "{";
      body += "\"before\":";
      body += "{\"internalFree\":" + std::to_string(phase.before.internalFree);
      status_json::appendUnsignedField(body, "internalLargest", phase.before.internalLargest);
      status_json::appendUnsignedField(body, "dmaFree", phase.before.dmaFree);
      status_json::appendUnsignedField(body, "dmaLargest", phase.before.dmaLargest);
      body += "}";
      appendMemory("after", phase.after);
      body += "}";
    };
    status_json::appendFieldPrefix(body, "wifiStartupPhases");
    body += "{";
    // First member is emitted without appendFieldPrefix's comma contract.
    body += "\"mode\":{\"before\":{\"internalFree\":" +
            std::to_string(transferStatus.networkStart.mode.before.internalFree);
    status_json::appendUnsignedField(body, "internalLargest",
        transferStatus.networkStart.mode.before.internalLargest);
    status_json::appendUnsignedField(body, "dmaFree",
        transferStatus.networkStart.mode.before.dmaFree);
    status_json::appendUnsignedField(body, "dmaLargest",
        transferStatus.networkStart.mode.before.dmaLargest);
    body += "}";
    appendMemory("after", transferStatus.networkStart.mode.after);
    body += "}";
    appendTransition("ramStorage", transferStatus.networkStart.ramStorage);
    appendTransition("accessPoint", transferStatus.networkStart.accessPoint);
    body += "}";
  }
  const auto &failure = transferStatus.lastTransferFailure;
  if (failure.reason != device_transfer::TransferFailureReason::None) {
    status_json::appendFieldPrefix(body, "firstTransferFailure");
    body += "{\"reason\":\"";
    body += device_transfer::transferFailureReasonName(failure.reason);
    body += "\"";
    const auto appendSigned = [&body](const char *key, int32_t value) {
      status_json::appendFieldPrefix(body, key);
      body += std::to_string(value);
    };
    status_json::appendUnsignedField(body, "atMs", failure.atMs);
    status_json::appendUnsignedField(body, "generation", failure.generation);
    status_json::appendUnsignedField(body, "headerBytes", failure.responseHeaderBytes);
    status_json::appendUnsignedField(body, "bodyBytes", failure.responseBodyBytes);
    status_json::appendUnsignedField(body, "inputBytes", failure.inputBytes);
    status_json::appendUnsignedField(body, "offsetBytes", failure.offsetBytes);
    status_json::appendUnsignedField(body, "attemptedBytes", failure.attemptedBytes);
    status_json::appendUnsignedField(body, "elapsedSinceProgressMs", failure.elapsedSinceProgressMs);
    appendSigned("rawTlsResult", failure.rawTlsResult);
    appendSigned("immediateErrno", failure.immediateErrno);
    status_json::appendBoolField(body, "firstFatalSeen", failure.firstFatalSeen);
    appendSigned("firstFatalTlsResult", failure.firstFatalTlsResult);
    appendSigned("firstFatalErrno", failure.firstFatalErrno);
    appendSigned("pollResult", failure.pollResult);
    appendSigned("pollFlags", failure.pollFlags);
    status_json::appendUnsignedField(body, "tlsWriteCalls", failure.tlsWriteCalls);
    status_json::appendUnsignedField(body, "wantReadCalls", failure.wantReadCalls);
    status_json::appendUnsignedField(body, "wantWriteCalls", failure.wantWriteCalls);
    status_json::appendUnsignedField(body, "rawZeroCalls", failure.rawZeroCalls);
    status_json::appendUnsignedField(body, "fatalWriteCalls", failure.fatalWriteCalls);
    status_json::appendUnsignedField(body, "positivePartialCalls", failure.positivePartialCalls);
    status_json::appendUnsignedField(body, "lastWriteDurationUs", failure.lastWriteDurationUs);
    status_json::appendUnsignedField(body, "fileRequested", failure.fileRequested);
    status_json::appendUnsignedField(body, "fileReturned", failure.fileReturned);
    appendSigned("fileErrno", failure.fileErrno);
    status_json::appendBoolField(body, "fileError", failure.fileError);
    status_json::appendBoolField(body, "fileEof", failure.fileEof);
    status_json::appendStringField(body, "fileAbortBranch",
        device_transfer::transferFileAbortBranchName(failure.fileAbortBranch));
    status_json::appendUnsignedField(body, "authorizationBits", failure.authorizationBits);
    status_json::appendFieldPrefix(body, "memory");
    body += "{\"internalFree\":" + std::to_string(failure.memory.internalFree);
    status_json::appendUnsignedField(body, "internalLargest", failure.memory.internalLargest);
    status_json::appendUnsignedField(body, "dmaFree", failure.memory.dmaFree);
    status_json::appendUnsignedField(body, "dmaLargest", failure.memory.dmaLargest);
    status_json::appendUnsignedField(body, "psramFree", failure.memory.psramFree);
    status_json::appendUnsignedField(body, "psramLargest", failure.memory.psramLargest);
    body += "}}";
  }
  if (!firmware_maintenance::active()) {
    status_json::appendFieldPrefix(body, "storage");
    body += "{\"backend\":\"";
    body += status_json::escape(storage.storageBackendName());
    body += "\"";
    status_json::appendBoolField(body, "powerCycleRequired",
                        storage.storagePowerCycleRequired());
    body += "}";
  }
  {
    // The position source: which input populates the shared position record
    // now and, where a receiver is fitted, the receiver's state. A diagnostic
    // reading for the app's developer settings; it never carries a
    // coordinate.
    const uint32_t nowMs = millis();
    status_json::appendFieldPrefix(body, "positionSource");
    body += "{\"active\":\"";
    body += position_source::activeSourceName(nowMs);
    body += "\"";
    // The device's uptime lets the app tell a frozen report from a frozen
    // reader: counters that stop while uptime advances are the reader's.
    status_json::appendUnsignedField(body, "uptimeMs", nowMs);
    status_json::appendBoolField(body, "gnssFitted", position_source::gnssFitted());
    if (position_source::gnssFitted()) {
      const position_source::GnssStatus gnss = position_source::gnssStatus();
      status_json::appendStringField(body, "module", position_source::moduleName());
      status_json::appendStringField(body, "transport",
                                     position_source::transportName());
      status_json::appendBoolField(body, "readerStarted", gnss.readerStarted);
      status_json::appendUnsignedField(body, "startFailures", gnss.startFailures);
      status_json::appendBoolField(body, "present", gnss.portOpen);
      status_json::appendBoolField(body, "locked", gnss.probeLocked);
      status_json::appendBoolField(body, "fixValid", gnss.fixValid);
      status_json::appendUnsignedField(body, "satellites", gnss.satellites);
      status_json::appendUnsignedField(body, "fixes", gnss.fixes);
      status_json::appendUnsignedField(body, "sentences", gnss.validSentences);
      status_json::appendUnsignedField(body, "invalid", gnss.invalidSentences);
      if (gnss.lastFixMs != 0) {
        // A fix that lands between the clock read and the snapshot is new.
        const int32_t ageMs = static_cast<int32_t>(nowMs - gnss.lastFixMs);
        status_json::appendUnsignedField(
            body, "lastFixAgeMs", ageMs > 0 ? static_cast<uint32_t>(ageMs) : 0U);
      }
      status_json::appendUnsignedField(body, "resetPulses", gnss.resetPulses);
    }
    body += "}";
  }
  status_json::appendFieldPrefix(body, "maintenance");
  body += "{\"supported\":";
  body += kFirmwareMaintenanceSupported ? "true" : "false";
  status_json::appendBoolField(body, "active", firmware_maintenance::active());
  status_json::appendStringField(
      body, "stage",
      firmware_maintenance::stageName(firmware_maintenance::stage()));
  status_json::appendUnsignedField(body, "correlation",
                          firmware_maintenance::correlation());
  body += "}";

  status_json::appendFieldPrefix(body, "resources");
  body += "{\"internalFree\":";
  body += std::to_string(transferStatus.internalFree);
  status_json::appendUnsignedField(body, "internalLargest",
                          transferStatus.internalLargest);
  status_json::appendUnsignedField(body, "dmaFree", transferStatus.dmaFree);
  status_json::appendUnsignedField(body, "dmaLargest", transferStatus.dmaLargest);
  status_json::appendUnsignedField(body, "psramFree", transferStatus.psramFree);
  status_json::appendUnsignedField(body, "psramLargest", transferStatus.psramLargest);
  status_json::appendUnsignedField(body, "minimumInternalFree",
                          transferStatus.minimumInternalFree);
  status_json::appendUnsignedField(body, "minimumInternalLargest",
                          transferStatus.minimumInternalLargest);
  status_json::appendUnsignedField(body, "minimumDmaFree",
                          transferStatus.minimumDmaFree);
  status_json::appendUnsignedField(body, "minimumDmaLargest",
                          transferStatus.minimumDmaLargest);
  status_json::appendUnsignedField(body, "minimumPsramFree",
                          transferStatus.minimumPsramFree);
  status_json::appendUnsignedField(body, "minimumPsramLargest",
                          transferStatus.minimumPsramLargest);
  status_json::appendUnsignedField(body, "workerStackHighWaterBytes",
                          transferStatus.workerStackHighWaterBytes);
  status_json::appendUnsignedField(body, "internalOwnerStackHighWaterBytes",
                          transferStatus.internalOwnerStackHighWaterBytes);
  status_json::appendStringField(body, "phase", transferStatus.resourcePhase);
  body += "}";

  firmware_update::FirmwareUpdateStatus firmwareStatus =
      firmwareUpdateHttp.status();
#if defined(WAVESHARE_AMOLED_175) || defined(WAVESHARE_AMOLED_206)
  const boot_diagnostics::Snapshot bootStatus = boot_diagnostics::snapshot();
  status_json::appendFieldPrefix(body, "bootCheckpoint");
  body += "{\"schemaVersion\":1";
  status_json::appendStringField(body, "target", firmwareStatus.target);
  status_json::appendStringField(body, "profile", firmwareStatus.runningProfile);
  status_json::appendStringField(body, "gitSha", firmwareStatus.runningGitSha);
  status_json::appendStringField(body, "version", firmwareStatus.runningVersion);
  status_json::appendUnsignedField(body, "build", firmwareStatus.runningBuild);
  status_json::appendUnsignedField(body, "bootSequence", bootStatus.bootSequence);
  status_json::appendUnsignedField(body, "bootFingerprint",
                          bootStatus.firmwareFingerprint);
  status_json::appendBoolField(body, "normalReady", bootStatus.ready);
  status_json::appendBoolField(body, "maintenance", bootStatus.firmwareMaintenance);
  status_json::appendStringField(body, "otaState", firmwareStatus.otaState);
  body += "}";
#endif
  status_json::appendFieldPrefix(body, "firmware");
  body += "{\"status\":\"";
  body += status_json::escape(firmwareStatus.status);
  body += "\"";
  status_json::appendStringField(body, "target", firmwareStatus.target);
  status_json::appendStringField(body, "version", firmwareStatus.runningVersion);
  status_json::appendUnsignedField(body, "build", firmwareStatus.runningBuild);
  status_json::appendStringField(body, "gitSha", firmwareStatus.runningGitSha);
  status_json::appendUnsignedField(body, "updaterProtocol",
                          firmware_metadata::kUpdaterProtocolVersion);
  status_json::appendBoolField(body, "otaEligible", firmwareStatus.otaEligible);
  status_json::appendStringField(body, "eligibilityCode",
                        firmwareStatus.eligibilityCode);
  status_json::appendStringField(body, "inactivePartition",
                        firmwareStatus.inactivePartition);
  status_json::appendStringField(body, "runningPartition",
                        firmwareStatus.runningPartition);
  status_json::appendStringField(body, "profile", firmwareStatus.runningProfile);
  status_json::appendStringField(body, "otaState", firmwareStatus.otaState);
  status_json::appendUnsignedField(body, "maxImageBytes",
                          firmwareStatus.maxImageBytes);
  status_json::appendUnsignedField(body, "receivedBytes",
                          firmwareStatus.receivedBytes);
  status_json::appendUnsignedField(body, "totalBytes", firmwareStatus.totalBytes);
  status_json::appendUnsignedField(
      body, "flashOwnerStackHighWaterBytes",
      firmwareStatus.flashOwnerStackHighWaterBytes);
  if (!firmwareStatus.errorCode.empty()) {
    status_json::appendFieldPrefix(body, "lastError");
    body += "{\"code\":\"";
    body += status_json::escape(firmwareStatus.errorCode);
    body += "\"";
    status_json::appendStringField(body, "message", firmwareStatus.errorMessage);
    body += "}";
  }
  body += "}}";
  return body;
}

static void notifyMapTransferStatus(NimBLECharacteristic *pChar, Recipient recipient) {
  if (!recipient.session || !ownerLink().owns(recipient)) return;
  if (pChar == nullptr) {
    pChar = mapTransferStatusCharacteristic;
  }
  if (pChar == nullptr) {
    return;
  }
  if (deviceTransferHttp.workerRetiring()) {
    queueTransferControl(ble_transfer::Action::None, ble_transfer::NotifyMap);
    return;
  }
  if (pendingMapTransferStatusChunks.active()) {
    pendingMapTransferStatusRefresh = true;
    pumpPendingMapTransferStatusChunks();
    return;
  }

  static map_transfer_status_protocol::ChunkSession chunkSession;
  const std::string body = mapTransferStatusJson();
  const uint16_t peerMtu = ownerLink().mtu;
  if (map_transfer_status_protocol::fitsAuthenticatedNotification(
          body.size() + 4U, peerMtu, kDeferredNotificationBytes)) {
    const std::string legacy = "MSTS" + body;
    if (notifyAuthenticatedNavigation(
            pChar, reinterpret_cast<const uint8_t *>(legacy.data()),
            legacy.size(), NotificationKind::Bulk, recipient)) {
      Serial.printf("BLE Map Transfer: status notified (%u bytes, MTU %u)\n",
                    (unsigned)legacy.size(), (unsigned)peerMtu);
      return;
    }
  }
  const size_t chunkBytes =
      map_transfer_status_protocol::chunkPayloadBytes(peerMtu);
  if (chunkBytes == 0) {
    Serial.printf(
        "BLE Map Transfer: MTU %u cannot carry authenticated status chunks\n",
        static_cast<unsigned>(peerMtu));
    return;
  }
  const size_t chunkCount = (body.size() + chunkBytes - 1) / chunkBytes;
  if (chunkCount == 0 || chunkCount > 255) {
    Serial.printf("BLE Map Transfer: status too large (%u bytes)\n",
                  (unsigned)body.size());
    return;
  }
  const uint8_t transferId = chunkSession.transferIdFor(body);
  pendingMapTransferStatusRecipient = recipient;
  if (!pendingMapTransferStatusChunks.begin(body, transferId, chunkBytes)) {
    Serial.printf("BLE Map Transfer: status too large (%u bytes)\n",
                  (unsigned)body.size());
    return;
  }
  pendingMapTransferStatusContinuation.store(true,
                                             std::memory_order_release);
  pumpPendingMapTransferStatusChunks();
}

static void pumpPendingMapTransferStatusChunks() {
  if (!pendingMapTransferStatusChunks.active()) {
    pendingMapTransferStatusContinuation.store(false,
                                               std::memory_order_release);
    return;
  }
  const bool canReply = bleSessionAuthenticated &&
      ownerLink().owns(pendingMapTransferStatusRecipient) &&
      mapTransferStatusCharacteristic != nullptr;
  if (!canReply || deviceTransferHttp.workerRetiring()) {
    // Drop the stale body, but keep the same owner's request for a fresh
    // snapshot once the retiring worker has released its resources.
    if (canReply)
      queueTransferControl(ble_transfer::Action::None, ble_transfer::NotifyMap);
    pendingMapTransferStatusRefresh = false;
    pendingMapTransferStatusChunks.reset();
    pendingMapTransferStatusContinuation.store(false,
                                               std::memory_order_release);
    return;
  }

  const uint8_t available = deferredNotificationAvailableCapacity();
  for (uint8_t slot = 0;
       slot < available && pendingMapTransferStatusChunks.active(); ++slot) {
    // The initial count bounds this pass. A callback can claim a slot
    // between chunks, so check again before protecting each new frame.
    if (!ble_notification_dispatch_policy::canQueueChunk(
            deferredNotificationAvailableCapacity(NotificationKind::Control)))
      return;
    const std::string frame = pendingMapTransferStatusChunks.nextFrame();
    if (frame.empty() ||
        !notifyAuthenticatedNavigation(
            mapTransferStatusCharacteristic,
            reinterpret_cast<const uint8_t *>(frame.data()), frame.size(),
            NotificationKind::Bulk, pendingMapTransferStatusRecipient)) {
      return;
    }
    pendingMapTransferStatusChunks.advance();
  }

  if (!pendingMapTransferStatusChunks.active()) {
    pendingMapTransferStatusChunks.reset();
    pendingMapTransferStatusContinuation.store(false,
                                               std::memory_order_release);
    if (pendingMapTransferStatusRefresh) {
      pendingMapTransferStatusRefresh = false;
      queueTransferControl(ble_transfer::Action::None, ble_transfer::NotifyMap);
    }
  }
}

static void sendGenericTransferStatus(NimBLECharacteristic *pChar) {
  if (deviceTransferHttp.workerRetiring()) {
    queueTransferControl(ble_transfer::Action::None, ble_transfer::NotifyGeneric);
    return;
  }
  const auto recipient = ownerLink().recipient();
  if (!recipient.session) return;
  if (pChar == nullptr) {
    pChar = mapTransferStatusCharacteristic;
  }
  if (pChar == nullptr) {
    return;
  }
  if (pendingDeviceTransferStatusChunks.active()) {
    // Finish the accepted stream first, then answer with current state. A
    // policy command or poll arriving under backpressure must not lose its
    // response, and restarting here would starve the central's reassembly.
    pendingDeviceTransferStatusRefresh = true;
    pumpPendingDeviceTransferStatusChunks();
    return;
  }

  std::string body = genericTransferStatusJson();
  const uint16_t peerMtu = ownerLink().mtu;
  // Do not allocate/protect a whole DSTS response that cannot fit the ATT MTU.
  // This path runs concurrently with first Wi-Fi admission on the HTTP worker.
  if (map_transfer_status_protocol::fitsAuthenticatedNotification(
          body.size() + 4U, peerMtu, kDeferredNotificationBytes)) {
    const std::string response = "DSTS" + body;
    if (notifyAuthenticatedNavigation(
            pChar, reinterpret_cast<const uint8_t *>(response.data()),
            response.size(), NotificationKind::Bulk, recipient)) {
      Serial.printf("BLE Device Transfer: status notified (%u bytes)\n",
                    static_cast<unsigned>(response.size()));
      return;
    }
  }
  const size_t chunkBytes =
      map_transfer_status_protocol::chunkPayloadBytes(peerMtu);
  const size_t chunkCount =
      chunkBytes == 0 ? 0 : (body.size() + chunkBytes - 1) / chunkBytes;
  if (chunkCount == 0 || chunkCount > 255) {
    Serial.printf(
        "BLE Device Transfer: status cannot fit MTU %u (%u bytes)\n",
        static_cast<unsigned>(peerMtu),
        static_cast<unsigned>(body.size()));
    return;
  }
  pendingDeviceTransferStatusRecipient = recipient;
  if (!pendingDeviceTransferStatusChunks.beginStable(std::move(body),
                                                     chunkBytes)) {
    Serial.printf("BLE Device Transfer: status too large (%u bytes)\n",
                  static_cast<unsigned>(body.size()));
    return;
  }
  pendingDeviceTransferStatusContinuation.store(true,
                                                std::memory_order_release);
  pumpPendingDeviceTransferStatusChunks();
}

// BEGIN device transfer status pump
static void resetPendingDeviceTransferStatusChunks() {
  pendingDeviceTransferStatusChunks.discardStable();
  pendingDeviceTransferStatusRefresh = false;
  pendingDeviceTransferStatusContinuation.store(false,
                                                std::memory_order_release);
}

static void rejectDeviceStatusAllocation() {
  // Drop retained plaintext, including partial transfers. The next
  // authorized request gets a new stream ID. Never spin on allocation.
  resetPendingDeviceTransferStatusChunks();
  Serial.println("BLE DSTS: insufficient memory, status dropped");
}

static void sendPendingDeviceTransferStatusChunks() {
  if (!pendingDeviceTransferStatusChunks.active()) {
    pendingDeviceTransferStatusContinuation.store(false,
                                                  std::memory_order_release);
    return;
  }
  if (!bleSessionAuthenticated || deviceTransferHttp.workerRetiring() ||
      !ownerLink().owns(pendingDeviceTransferStatusRecipient) ||
      mapTransferStatusCharacteristic == nullptr) {
    pendingDeviceTransferStatusChunks.discardStable();
    pendingDeviceTransferStatusRefresh = false;
    pendingDeviceTransferStatusContinuation.store(false,
                                                  std::memory_order_release);
    return;
  }

  const uint8_t available = deferredNotificationAvailableCapacity();
  for (uint8_t slot = 0;
       slot < available && pendingDeviceTransferStatusChunks.active();
       ++slot) {
    if (!ble_notification_dispatch_policy::canQueueChunk(
            deferredNotificationAvailableCapacity(NotificationKind::Control)))
      return;
    const std::string frame =
        pendingDeviceTransferStatusChunks.nextFrame("DSTC");
    if (frame.empty() ||
        !notifyAuthenticatedNavigation(
            mapTransferStatusCharacteristic,
            reinterpret_cast<const uint8_t *>(frame.data()), frame.size(),
            NotificationKind::Bulk, pendingDeviceTransferStatusRecipient)) {
      return;
    }
    pendingDeviceTransferStatusChunks.advance();
  }

  if (!pendingDeviceTransferStatusChunks.active()) {
    const size_t bodySize = pendingDeviceTransferStatusChunks.bodySize();
    const size_t chunkCount = pendingDeviceTransferStatusChunks.chunkCount();
    pendingDeviceTransferStatusChunks.finishStable();
    pendingDeviceTransferStatusContinuation.store(false,
                                                  std::memory_order_release);
    Serial.printf(
        "BLE Device Transfer: status notified (%u bytes, %u chunks)\n",
        static_cast<unsigned>(bodySize),
        static_cast<unsigned>(chunkCount));
    if (pendingDeviceTransferStatusRefresh) {
      pendingDeviceTransferStatusRefresh = false;
      queueTransferControl(ble_transfer::Action::None,
                           ble_transfer::NotifyGeneric);
    }
  }
}

static void pumpPendingDeviceTransferStatusChunks() {
  try {
    sendPendingDeviceTransferStatusChunks();
  } catch (const std::bad_alloc &) {
    rejectDeviceStatusAllocation();
  }
}
// END device transfer status pump

static void notifyGenericTransferStatus(NimBLECharacteristic *pChar) {
  try {
    sendGenericTransferStatus(pChar);
  } catch (const std::bad_alloc &) {
    rejectDeviceStatusAllocation();
  }
}

// BEGIN map session ready
// A map status and a device status take about twenty notifications each and
// leave in queue order, one per owner-loop pass. Composed before the listener
// is up they carry no address and only delay the phone's Wi-Fi join, so hold
// them until the session details are queued, the start failed, or this passes.
constexpr uint32_t kMapSessionReadyHoldMs = 2000;

static bool mapSessionStartHoldsStatus() {
  return pendingMapSessionReady &&
         millis() - pendingMapSessionReadySinceMs < kMapSessionReadyHoldMs;
}

static void armMapSessionReady() {
  pendingMapSessionReadyRecipient = ownerLink().recipient();
  pendingMapSessionReadySinceMs = millis();
  pendingMapSessionReady = true;
}

static void pumpPendingMapSessionReady() {
  if (!pendingMapSessionReady)
    return;
  // Only the owner session that entered map mode receives the credentials.
  const bool entryOwner =
      bleSessionAuthenticated &&
      ownerLink().owns(pendingMapSessionReadyRecipient) &&
      mapTransferStatusCharacteristic != nullptr;
  device_transfer::SessionReady ready;
  const auto start = entryOwner ? deviceTransferHttp.sessionStart(ready)
                                : device_transfer::SessionStart::Stopped;
  if (start == device_transfer::SessionStart::Starting)
    return;
  if (start == device_transfer::SessionStart::Ready) {
    const std::string frame =
        device_transfer::session_ready_protocol::encodeMapSession(ready);
    if (!frame.empty() &&
        map_transfer_status_protocol::fitsAuthenticatedNotification(
            frame.size(), ownerLink().mtu, kDeferredNotificationBytes)) {
      const bool queued =
          deferredNotificationAvailableCapacity(NotificationKind::Control) >
              0 &&
          notifyAuthenticatedNavigation(
              mapTransferStatusCharacteristic,
              reinterpret_cast<const uint8_t *>(frame.data()), frame.size(),
              NotificationKind::Control, pendingMapSessionReadyRecipient);
      if (!queued && mapSessionStartHoldsStatus())
        return; // Queue or ownership lock busy; retry on the next pass.
      if (queued) {
        // A status begun before the listener was up has no address and must
        // not follow this message.
        resetPendingDeviceTransferStatusChunks();
        Serial.printf("BLE Device Transfer: session ready notified "
                      "(%u bytes, %lu ms after entry)\n",
                      static_cast<unsigned>(frame.size()),
                      static_cast<unsigned long>(
                          millis() - pendingMapSessionReadySinceMs));
      }
    }
  }
  pendingMapSessionReady = false;
  // Answers the entry and every status request held since.
  queueTransferControl(ble_transfer::Action::None,
                       ble_transfer::NotifyMap | ble_transfer::NotifyGeneric);
}
// END map session ready

static void notifyRendererDiagnosticsStatus(NimBLECharacteristic *pChar) {
#if FIRMWARE_DIAGNOSTICS
  const auto recipient = ownerLink().recipient();
  if (!recipient.session) return;
  if (pChar == nullptr) {
    pChar = mapTransferStatusCharacteristic;
  }
  if (pChar == nullptr ||
      !bleSessionSupportsRendererDiagnostics.load(std::memory_order_acquire)) {
    return;
  }
  if (pendingRendererDiagnosticsChunks.active()) {
    pumpPendingRendererDiagnosticsChunks();
    return;
  }

  const std::string body =
      renderer_diagnostics::toJson(renderer_diagnostics::snapshot());
  if (body.empty()) {
    Serial.println(
        "BLE Renderer Diagnostics: snapshot serialization unavailable");
    return;
  }
  const uint16_t peerMtu = ownerLink().mtu;
  if (map_transfer_status_protocol::fitsAuthenticatedNotification(
          body.size() + renderer_diagnostics_ble_protocol::PREFIX_BYTES,
          peerMtu, kDeferredNotificationBytes)) {
    const std::string direct =
        std::string(
            renderer_diagnostics_ble_protocol::METRICS_RESPONSE_PREFIX) +
        body;
    if (notifyAuthenticatedNavigation(
            pChar, reinterpret_cast<const uint8_t *>(direct.data()),
            direct.size(), NotificationKind::Bulk, recipient)) {
      Serial.printf(
          "BLE Renderer Diagnostics: snapshot notified (%u bytes)\n",
          static_cast<unsigned>(body.size()));
      return;
    }
  }

  const size_t chunkBytes =
      map_transfer_status_protocol::chunkPayloadBytes(peerMtu);
  const size_t chunkCount =
      chunkBytes == 0 ? 0 : (body.size() + chunkBytes - 1) / chunkBytes;
  if (chunkCount == 0 || chunkCount > 255) {
    Serial.printf(
        "BLE Renderer Diagnostics: snapshot cannot fit MTU %u (%u bytes)\n",
        static_cast<unsigned>(peerMtu), static_cast<unsigned>(body.size()));
    return;
  }
  static map_transfer_status_protocol::ChunkSession chunkSession;
  const uint8_t transferId = chunkSession.transferIdFor(body);
  pendingRendererDiagnosticsRecipient = recipient;
  if (!pendingRendererDiagnosticsChunks.begin(body, transferId, chunkBytes)) {
    Serial.printf(
        "BLE Renderer Diagnostics: snapshot too large (%u bytes)\n",
        static_cast<unsigned>(body.size()));
    return;
  }
  pendingRendererDiagnosticsContinuation.store(true,
                                               std::memory_order_release);
  pumpPendingRendererDiagnosticsChunks();
#else
  (void)pChar;
#endif
}

static void pumpPendingRendererDiagnosticsChunks() {
#if FIRMWARE_DIAGNOSTICS
  if (!pendingRendererDiagnosticsChunks.active()) {
    pendingRendererDiagnosticsContinuation.store(false,
                                                 std::memory_order_release);
    return;
  }
  if (!bleSessionAuthenticated ||
      !ownerLink().owns(pendingRendererDiagnosticsRecipient) ||
      mapTransferStatusCharacteristic == nullptr) {
    pendingRendererDiagnosticsChunks.reset();
    pendingRendererDiagnosticsContinuation.store(false,
                                                 std::memory_order_release);
    return;
  }

  const uint8_t available = deferredNotificationAvailableCapacity();
  for (uint8_t slot = 0;
       slot < available && pendingRendererDiagnosticsChunks.active(); ++slot) {
    if (!ble_notification_dispatch_policy::canQueueChunk(
            deferredNotificationAvailableCapacity(NotificationKind::Control)))
      return;
    const std::string frame = pendingRendererDiagnosticsChunks.nextFrame(
        renderer_diagnostics_ble_protocol::METRICS_CHUNK_PREFIX);
    if (frame.empty() ||
        !notifyAuthenticatedNavigation(
            mapTransferStatusCharacteristic,
            reinterpret_cast<const uint8_t *>(frame.data()), frame.size(),
            NotificationKind::Bulk, pendingRendererDiagnosticsRecipient)) {
      return;
    }
    pendingRendererDiagnosticsChunks.advance();
  }

  if (!pendingRendererDiagnosticsChunks.active()) {
    const size_t bodySize = pendingRendererDiagnosticsChunks.bodySize();
    const size_t chunkCount = pendingRendererDiagnosticsChunks.chunkCount();
    pendingRendererDiagnosticsChunks.reset();
    pendingRendererDiagnosticsContinuation.store(false,
                                                 std::memory_order_release);
    Serial.printf(
        "BLE Renderer Diagnostics: snapshot notified (%u bytes, %u chunks)\n",
        static_cast<unsigned>(bodySize),
        static_cast<unsigned>(chunkCount));
  }
#endif
}

static void queueTransferControl(ble_transfer::Action action,
                                 uint8_t notifications) {
  pendingTransferControl.merge(action, notifications);
  ui_scheduler::notify(ui_scheduler::WakeReason::Ble);
}

static void queueTlsRotationControl(ble_transfer::Action action,
                                    const std::string &fingerprint = "") {
  portENTER_CRITICAL(&pendingTlsRotationMux);
  std::memset(pendingTlsRotationFingerprint, 0,
              sizeof(pendingTlsRotationFingerprint));
  if (fingerprint.size() ==
      device_transfer::TLS_CERTIFICATE_SHA256_HEX_BYTES) {
    std::memcpy(pendingTlsRotationFingerprint, fingerprint.data(),
                fingerprint.size());
  }
  portEXIT_CRITICAL(&pendingTlsRotationMux);
  queueTransferControl(action, ble_transfer::NotifyGeneric);
}

static std::string pendingTlsRotationFingerprintSnapshot() {
  char fingerprint[sizeof(pendingTlsRotationFingerprint)] = {};
  portENTER_CRITICAL(&pendingTlsRotationMux);
  std::memcpy(fingerprint, pendingTlsRotationFingerprint,
              sizeof(fingerprint));
  portEXIT_CRITICAL(&pendingTlsRotationMux);
  return fingerprint;
}

static bool handleRendererDiagnosticsCommand(const std::string &value,
                                             const char *authLabel) {
  const bool metricsPrefix =
      value.size() >= renderer_diagnostics_ble_protocol::PREFIX_BYTES &&
      std::memcmp(value.data(),
                  renderer_diagnostics_ble_protocol::METRICS_REQUEST_PREFIX,
                  renderer_diagnostics_ble_protocol::PREFIX_BYTES) == 0;
  const bool markerPrefix =
      renderer_diagnostics_ble_protocol::hasRouteMarkerPrefix(
          reinterpret_cast<const uint8_t *>(value.data()), value.size());
  const bool windowPrefix =
      renderer_diagnostics_ble_protocol::hasWindowRequestPrefix(
          reinterpret_cast<const uint8_t *>(value.data()), value.size());
  if (!metricsPrefix && !markerPrefix && !windowPrefix)
    return false;

  power_metrics::noteBlePacket(power_metrics::BlePacketClass::Control);
  if (!requireAuthenticated(authLabel))
    return true;

#if !FIRMWARE_DIAGNOSTICS
  Serial.println("BLE Renderer Diagnostics: unavailable in this build");
  return true;
#else
  if (!bleSessionSupportsRendererDiagnostics.load(std::memory_order_acquire)) {
    Serial.println("BLE Renderer Diagnostics: capability was not negotiated");
    return true;
  }
  if (metricsPrefix) {
    if (!renderer_diagnostics_ble_protocol::isMetricsRequest(
            reinterpret_cast<const uint8_t *>(value.data()), value.size())) {
      Serial.println("BLE Renderer Diagnostics: malformed metrics request");
      return true;
    }
    constexpr uint32_t kMinimumMetricsRequestIntervalMs = 1000;
    const uint32_t nowMs = millis();
    const uint32_t previousMs =
        lastRendererMetricsRequestMs.load(std::memory_order_acquire);
    if (previousMs != 0 &&
        static_cast<uint32_t>(nowMs - previousMs) <
            kMinimumMetricsRequestIntervalMs) {
      Serial.println("BLE Renderer Diagnostics: metrics request rate limited");
      return true;
    }
    lastRendererMetricsRequestMs.store(nowMs, std::memory_order_release);
    queueTransferControl(ble_transfer::Action::None,
                         ble_transfer::NotifyRendererDiagnostics);
    return true;
  }

  if (windowPrefix) {
    renderer_diagnostics_ble_protocol::WindowRequest request;
    if (!renderer_diagnostics_ble_protocol::decodeWindowRequest(
            reinterpret_cast<const uint8_t *>(value.data()), value.size(),
            request)) {
      Serial.println("BLE Renderer Diagnostics: malformed window request");
      return true;
    }
    constexpr uint32_t kMinimumWindowRequestIntervalMs = 1000;
    const uint32_t nowMs = millis();
    const uint32_t previousMs =
        lastRendererWindowRequestMs.load(std::memory_order_acquire);
    const uint8_t previousProfile =
        lastRendererWindowRequestProfile.load(std::memory_order_acquire);
    const bool cleanup =
        renderer_diagnostics_ble_protocol::isCurrentProfileCleanup(
            request, previousProfile);
    if (previousMs != 0 &&
        static_cast<uint32_t>(nowMs - previousMs) <
            kMinimumWindowRequestIntervalMs &&
        !cleanup) {
      Serial.println("BLE Renderer Diagnostics: window request rate limited");
      return true;
    }
    lastRendererWindowRequestMs.store(nowMs, std::memory_order_release);
    lastRendererWindowRequestProfile.store(request.profile,
                                           std::memory_order_release);
    queueRendererWindowRequest(request);
    return true;
  }

  renderer_diagnostics_ble_protocol::RouteMarker marker;
  if (!renderer_diagnostics_ble_protocol::decodeRouteMarker(
          reinterpret_cast<const uint8_t *>(value.data()), value.size(),
          marker)) {
    Serial.println("BLE Renderer Diagnostics: malformed route marker");
    return true;
  }
  const bool accepted = renderer_diagnostics::noteRouteMarker(
      marker.fixtureSha256, sizeof(marker.fixtureSha256), marker.sampleIndex,
      marker.sampleCount, marker.loop, millis());
  if (!accepted)
    Serial.println("BLE Renderer Diagnostics: route marker rejected");
  return true;
#endif
}

static void cancelDiagnosticsSessionStart() {
  if (diagnosticsSessionMutex != nullptr &&
      xSemaphoreTake(diagnosticsSessionMutex, portMAX_DELAY) == pdTRUE) {
    diagnosticsSessionStartGeneration.fetch_add(1, std::memory_order_acq_rel);
    xSemaphoreGive(diagnosticsSessionMutex);
    return;
  }
  diagnosticsSessionStartGeneration.fetch_add(1, std::memory_order_acq_rel);
}

static void diagnosticsSessionStartTask(void *context) {
  const uint32_t generation = static_cast<uint32_t>(
      reinterpret_cast<uintptr_t>(context));
  const auto observePreparation = [generation](const char *phase, uint32_t elapsed, const char *code) {
    const auto stats = ride_diagnostics::stats();
    char fields[320] = {};
    const int bytes = snprintf(fields, sizeof(fields),
        "{\"generation\":%lu,\"phase\":\"%s\",\"durationMs\":%lu,\"code\":\"%s\","
        "\"queueDepth\":%u,\"droppedCount\":%lu,\"writtenCount\":%lu,\"storageErrorCount\":%lu}",
        static_cast<unsigned long>(generation), phase, static_cast<unsigned long>(elapsed), code,
        static_cast<unsigned>(stats.queueDepth), static_cast<unsigned long>(stats.dropped),
        static_cast<unsigned long>(stats.written), static_cast<unsigned long>(stats.storageErrors));
    if (bytes > 0 && static_cast<size_t>(bytes) < sizeof(fields))
      (void)ride_diagnostics::record(ride_diagnostics::Level::Info, "transfer", "diagnostics_preparation", fields);
  };
  const uint32_t preparationStarted = millis();
  observePreparation("requested", 0, "");
  // Own the retained-file snapshot before asking the writer to seal. The
  // writer serializes pruning and sealing, so completion proves that a prune
  // which began before this lease has finished while every later prune is
  // suppressed for the authenticated diagnostics session.
  ride_diagnostics::armTransferSnapshotLease();
  const ride_diagnostics::transfer_policy::StoragePreparation storageResult =
      storage.prepareDiagnosticsStorage();
  const bool storageReady =
      ride_diagnostics::transfer_policy::storageReady(storageResult);
  observePreparation("storage_returned", millis() - preparationStarted,
      ride_diagnostics::transfer_policy::storageFailure(storageResult).code);
  const uint32_t sealStarted = millis();
  const ride_diagnostics::transfer_policy::SealPreparation sealResult =
      storageReady ? ride_diagnostics::sealActiveChunkForTransfer()
                   : ride_diagnostics::transfer_policy::SealPreparation::
                         StorageUnavailable;
  observePreparation(storageReady ? "seal_returned" : "seal_skipped", millis() - sealStarted,
      storageReady ? ride_diagnostics::transfer_policy::sealFailure(sealResult).code
                   : ride_diagnostics::transfer_policy::storageFailure(storageResult).code);
  diagnosticsStorageResult = storageResult;
  diagnosticsSealResult = sealResult;
  diagnosticsSessionPreparationComplete.store(true, std::memory_order_release);
  // Publish only plain results, then park. No resources or callouts remain.
  for (;;)
    vTaskSuspend(nullptr);
}

// The worker reports to the owner task. Never enable a listener on the
// strength of a Watch link or a replacement owner session.
static Recipient diagnosticsStartRecipient{};

static void processCompletedDiagnosticsSessionStart() {
  if (!diagnosticsSessionPreparationComplete.load(std::memory_order_acquire) ||
      diagnosticsSessionStartTaskHandle == nullptr ||
      eTaskGetState(diagnosticsSessionStartTaskHandle) != eSuspended) {
    return;
  }
  // A suspended, non-current task is reclaimed synchronously. Merely observing
  // a completed bit (or waiting a fixed delay) does not prove its stack is free.
  vTaskDelete(diagnosticsSessionStartTaskHandle);
  diagnosticsSessionStartTaskHandle = nullptr;
  diagnosticsSessionPreparationComplete.store(false, std::memory_order_release);
  const uint32_t generation =
      diagnosticsSessionActiveGeneration.load(std::memory_order_acquire);
  const auto storageResult = diagnosticsStorageResult;
  const auto sealResult = diagnosticsSealResult;
  const bool storageReady = ride_diagnostics::transfer_policy::storageReady(storageResult);
  const bool ready = storageReady && ride_diagnostics::transfer_policy::sealReady(sealResult);
  bool stillCurrent = false;
  bool keepSnapshotLease = false;
  if (diagnosticsSessionMutex != nullptr &&
      xSemaphoreTake(diagnosticsSessionMutex, portMAX_DELAY) == pdTRUE) {
    stillCurrent =
        diagnosticsSessionStartGeneration.load(std::memory_order_acquire) ==
            generation &&
        ownerLink().owns(diagnosticsStartRecipient) &&
        !shutdownWritesClosed.load(std::memory_order_acquire) &&
        bleSessionSupportsRideDiagnostics.load(std::memory_order_acquire);
    if (ready && stillCurrent && !deviceTransferHttp.status().enabled) {
      const bool enabled = deviceTransferHttp.setEnabled(true, "diagnostics");
      if (!enabled) {
        const device_transfer::HttpTransferStatus startFailure =
            deviceTransferHttp.status();
        if (startFailure.lastErrorCode.empty()) {
          deviceTransferHttp.setLastError(
              "diagnostics_start_failed",
              "diagnostics storage was ready but the transfer server did not start");
        }
      } else {
        keepSnapshotLease = true;
      }
      const device_transfer::HttpTransferStatus startStatus =
          deviceTransferHttp.status();
      const char *startFailureCode =
          startStatus.lastErrorCode.empty()
              ? "diagnostics_start_failed"
              : startStatus.lastErrorCode.c_str();
      char fields[192] = {};
      if (enabled) {
        snprintf(fields, sizeof(fields), "%s",
                 ride_diagnostics::transfer_policy::usingInternalFallback(
                     storageResult)
                     ? "{\"active\":true,\"mode\":\"diagnostics\",\"storage\":\"internal_ffat\"}"
                     : "{\"active\":true,\"mode\":\"diagnostics\",\"storage\":\"removable_sd\"}");
      } else {
        snprintf(fields, sizeof(fields),
                 "{\"active\":false,\"mode\":\"diagnostics\",\"code\":\"%s\"}",
                 startFailureCode);
      }
      (void)ride_diagnostics::record(
          enabled ? ride_diagnostics::Level::Info
                  : ride_diagnostics::Level::Warning,
          "transfer", "diagnostics_transfer_entered", fields);
      Serial.printf(
          "BLE Device Transfer: diagnostics async enter applied, enabled=%d\n",
          enabled);
    } else if (stillCurrent) {
      const ride_diagnostics::transfer_policy::Failure failure =
          storageReady
              ? ride_diagnostics::transfer_policy::sealFailure(sealResult)
              : ride_diagnostics::transfer_policy::storageFailure(
                    storageResult);
      deviceTransferHttp.setLastError(
          ready ? "transfer_busy" : failure.code,
          ready ? "another transfer mode became active" : failure.message);
      Serial.println(
          "BLE Device Transfer: diagnostics async enter failed");
      char fields[192] = {};
      snprintf(fields, sizeof(fields),
               "{\"active\":false,\"mode\":\"diagnostics\",\"code\":\"%s\"}",
               ready ? "transfer_busy" : failure.code);
      (void)ride_diagnostics::record(
          ride_diagnostics::Level::Warning, "transfer",
          "diagnostics_transfer_entered", fields);
    }
    xSemaphoreGive(diagnosticsSessionMutex);
  }
  if (!keepSnapshotLease)
    ride_diagnostics::endTransferSnapshotLease();
  if (diagnosticsSessionActiveGeneration.load(std::memory_order_acquire) ==
      generation) {
    diagnosticsSessionStartInProgress.store(false,
                                            std::memory_order_release);
  }
}

static bool startDiagnosticsSessionAsync() {
  const auto owner = ownerLink();
  if (!owner.signedIn()) return false;
  if (diagnosticsSessionStartInProgress.exchange(
          true, std::memory_order_acq_rel)) {
    return owner.owns(diagnosticsStartRecipient) &&
           diagnosticsSessionActiveGeneration.load(
               std::memory_order_acquire) ==
           diagnosticsSessionStartGeneration.load(
               std::memory_order_acquire);
  }
  const uint32_t generation =
      diagnosticsSessionStartGeneration.fetch_add(
          1, std::memory_order_acq_rel) +
      1;
  diagnosticsStartRecipient = owner.recipient();
  diagnosticsSessionActiveGeneration.store(generation,
                                           std::memory_order_release);
  // The next DSTS revision represents this attempt, even while its worker is
  // sealing. A previous attempt's rejection must not cancel an admitted retry.
  // Clear before task creation so a fast failure from the new worker survives.
  deviceTransferHttp.setLastError("", "");
  if (xTaskCreatePinnedToCore(
          diagnosticsSessionStartTask, "diagnostics_start", 6144,
          reinterpret_cast<void *>(static_cast<uintptr_t>(generation)), 1,
          &diagnosticsSessionStartTaskHandle, 0) != pdPASS) {
    diagnosticsSessionStartInProgress.store(false,
                                            std::memory_order_release);
    diagnosticsSessionActiveGeneration.store(0,
                                              std::memory_order_release);
    return false;
  }
  return true;
}

static uint64_t currentAuthenticatedTransferSessionId() {
  if (!bleSessionAuthenticated || !deviceOwnershipReady ||
      deviceOwnershipMutex == nullptr ||
      xSemaphoreTake(deviceOwnershipMutex, pdMS_TO_TICKS(100)) != pdTRUE) {
    return 0;
  }
  const uint64_t sessionId = deviceOwnership.authenticatedOwnerSessionId();
  xSemaphoreGive(deviceOwnershipMutex);
  return sessionId;
}

// The owner rebinding the transfer session inside the grace window; the
// same owner is the only one who can authenticate, so no token rotates.
static void rebindTransferAfterLinkGrace() {
  if (!deviceTransferHttp.bleLinkGraceActive())
    return;
  const uint32_t elapsedMs =
      deviceTransferHttp.bleLinkGraceElapsedMs(millis());
  if (deviceTransferHttp.bindAuthenticatedBleSession(
          currentAuthenticatedTransferSessionId())) {
    recordTransferLinkGrace("rebound", elapsedMs);
  }
}

// BEGIN transfer link grace connect extension
static void extendTransferLinkGraceForConnect(uint32_t nowMs) {
  if (ownerLink().signedIn())
    return;
  // A link appearing while a transfer's link-loss grace window is open
  // moves its deadline (policy-bounded); the owner's reconnect under
  // transfer load has been seen to need several links.
  const uint32_t graceRemainingMs =
      deviceTransferHttp.extendBleLinkGraceForLink(nowMs);
  if (graceRemainingMs != 0)
    recordTransferLinkGrace("extended", graceRemainingMs);
}
// END transfer link grace connect extension

static map_status_work::Result probeMapEntry() {
  using map_status_work::Result;
  const bool mounted = storage.ensureSdMounted();
  if (!mounted) return Result::NoCard;
  return mapTransferHttp.refreshStreamStorageCapability(true)
             ? Result::Ready : Result::Unwritable;
}

static void finishMapEntry(map_status_work::Result result) {
  using map_status_work::Result;
  if (result == Result::NoCard) {
    mapTransferHttp.setLastError(
        "sd_unavailable", storage.mapStorageAvailable()
            ? "SD card is not readable; reinsert it and restart the device"
            : "no SD card was mounted at startup; insert one and restart the device");
  } else if (result == Result::Unwritable) {
    mapTransferHttp.setLastError("sd_unwritable", "SD card map storage is not writable");
  } else if (result != Result::Ready) {
    mapTransferHttp.setLastError("storage_busy", "map storage could not be checked");
  } else {
    const bool enabled = mapTransferHttp.setEnabled(true);
    if (enabled)
      armMapSessionReady();
    (void)ride_diagnostics::record(
        enabled ? ride_diagnostics::Level::Info : ride_diagnostics::Level::Warning,
        "map", "transfer_entered",
        enabled ? "{\"active\":true}" : "{\"active\":false}");
  }
}

// No BLE, LVGL, session secrets or notification queues on the storage task.
static void runMapStorageWork(void *) {
  using namespace map_status_work;
  Result result = Result::Failed;
  try {
    if (mapStorageWork.job() == Kind::Entry) {
      result = probeMapEntry();
    } else {
      const auto &snapshot = readActiveMapStatusSnapshot();
      if (snapshot.errorCode == "library_deferred") {
        result = Result::Paused;
      } else {
        activeMapStatusSnapshotStorage.value.streamSupported =
            mapTransferHttp.streamInstallSupported();
        result = Result::Ready;
      }
    }
  } catch (const std::bad_alloc &) {
    activePresentationCacheStorage.value.clear();
  }
  mapStorageWork.finish(result);
  ui_scheduler::notify(ui_scheduler::WakeReason::Ble);
}

static void requestMapStatus() {
  if (pendingMapTransferStatusChunks.active()) {
    pendingMapTransferStatusRefresh = true;
    return;
  }
  mapStorageWork.request(map_status_work::Kind::Status, ownerLink().recipient(), millis());
}

static void serviceMapStorageWork() {
  using namespace map_status_work;
  if (!mapStorageWork.pending()) {
    // A queued retry may have been cancelled before the worker took it.
    if (activeMapStatusSnapshotStorage.value.cursor.primary)
      activeMapStatusSnapshotStorage.value.cursor = {};
    return;
  }
  const auto recipient = mapStorageWork.owner();
  if (!ownerLink().owns(recipient)) mapStorageWork.cancel();
  const auto result = mapStorageWork.poll(
      millis(), mapTransferHttp.statusStorageRevision(),
      storage.mapStorageAvailable() && storage.getSdLoaded(), [] {
        // The previous worker has published completion before this callback.
        if (!mapStorageWork.resuming()) activeMapStatusSnapshotStorage.value.cursor = {};
        return mapView.requestStorageControl(runMapStorageWork, nullptr, true);
      });
  if (result == Result::Pending) return;
  activeMapStatusSnapshotStorage.value.cursor = {};

  // Keep owner admission closed until the entry has been applied or rejected.
  struct Complete {
    ~Complete() { mapStorageWork.cancel(); }
  } complete;
  const bool entry = mapStorageWork.entering();
  if (!bleSessionAuthenticated || !ownerLink().owns(recipient)) return;
  if (entry) {
    // Recheck all admission conditions after the asynchronous write probe.
    if (pendingTransferControl.transitionPending()) return;
    if (deviceTransferHttp.isSessionEnabled() ||
        diagnosticsSessionStartInProgress.load() ||
        mapTransferHttp.activationSnapshot().running ||
        !deviceTransferHttp.bindAuthenticatedBleSession(
            currentAuthenticatedTransferSessionId()) ||
        !ownerLink().owns(recipient)) {
      mapTransferHttp.setLastError("transfer_busy", "map transfer admission changed");
    } else {
      finishMapEntry(result);
    }
    if (!pendingMapSessionReady)
      queueTransferControl(ble_transfer::Action::None,
                           ble_transfer::NotifyMap | ble_transfer::NotifyGeneric);
    return;
  }
  if (result != Result::Ready) {
    // No mounted volume, allocation failure or bounded submit timeout. Never
    // reuse a previous selection or advertise an unverified writable card.
    auto &snapshot = activeMapStatusSnapshotStorage.value;
    snapshot.available = snapshot.streamSupported = false;
    snapshot.errorCode = result == Result::NoCard ? "active_missing" : "storage_busy";
    activePresentationCacheStorage.value.clear();
  }
  notifyMapTransferStatus(mapTransferStatusCharacteristic, recipient);
}

static void processPendingTransferControl() {
  if (pendingTransferControl.empty()) return;
  // Leave the latest command in the atomic mailbox. Disconnect cleanup still
  // runs immediately and can discard work from a previous owner.
  if (!pendingTransferControl.disconnectPending() && deviceTransferHttp.workerRetiring())
    return;
  struct Applying {
    Applying() { transferControlApplying.store(true); }
    ~Applying() { transferControlApplying.store(false); }
  } applying;
  const ble_transfer::Request request = pendingTransferControl.take();
  if (request.empty()) {
    return;
  }

  if (request.disconnectCleanup ||
      request.action != ble_transfer::Action::None) {
    // A mode transition needs a status snapshot of the state it just applied.
    // A BLE authorization boundary must additionally discard any plaintext
    // token or hotspot secret that belonged to the previous session.
    resetPendingDeviceTransferStatusChunks();
    pendingMapSessionReady = false;
    if (request.disconnectCleanup || request.action != ble_transfer::Action::EnableMap)
      mapStorageWork.cancel();
  }

  if (request.disconnectCleanup) {
    cancelDiagnosticsSessionStart();
    // Session credentials and request authorization were synchronously revoked
    // by the BLE disconnect callback. Finish mode-specific cleanup here.
    const std::string mode = deviceTransferHttp.status().mode;
    bool disabled = true;
    if (mode == "map") {
      disabled = mapTransferHttp.setEnabled(false);
    } else if (mode == "firmware") {
      disabled = firmwareUpdateHttp.setEnabled(false);
    } else if (mode == "debug" || mode == "diagnostics" ||
               device_debug::frameStore().active()) {
      disabled = stopActiveDeviceTransfer();
    }
    Serial.printf("BLE Device Transfer: disconnect cleanup applied, "
                  "mode=%s disabled=%d\n",
                  mode.c_str(), disabled);
  }

  if (deviceTransferHttp.workerRetiring()) {
    pendingTransferControl.defer(request);
    return;
  }
  const bool requiresAuthenticatedTransferBinding =
      request.action == ble_transfer::Action::EnableMap ||
      request.action == ble_transfer::Action::EnableFirmware ||
      request.action == ble_transfer::Action::PrepareFirmwareMaintenance ||
      request.action == ble_transfer::Action::EnableDebug ||
      request.action == ble_transfer::Action::EnableDiagnostics ||
      request.action == ble_transfer::Action::PrepareTlsIdentity ||
      request.action == ble_transfer::Action::CommitTlsIdentity ||
      request.action == ble_transfer::Action::CancelTlsIdentity;
  if (requiresAuthenticatedTransferBinding &&
      !deviceTransferHttp.bindAuthenticatedBleSession(
          currentAuthenticatedTransferSessionId())) {
    deviceTransferHttp.setLastError(
        "ble_owner_required",
        "device transfer requires the authenticated owner BLE session");
    if (request.notifications & ble_transfer::NotifyMap)
      requestMapStatus();
    if (request.notifications & ble_transfer::NotifyGeneric)
      notifyGenericTransferStatus(mapTransferStatusCharacteristic);
    Serial.println(
        "BLE Device Transfer: enter rejected, owner session unavailable");
    return;
  }
  if (requiresAuthenticatedTransferBinding &&
      diagnosticsSessionStartInProgress.load(std::memory_order_acquire)) {
    deviceTransferHttp.setLastError(
        "transfer_busy", "device diagnostics are still preparing storage");
    Serial.println(
        "BLE Device Transfer: enter rejected, diagnostics are preparing");
    if (request.notifications & ble_transfer::NotifyMap)
      requestMapStatus();
    if (request.notifications & ble_transfer::NotifyGeneric)
      notifyGenericTransferStatus(mapTransferStatusCharacteristic);
    return;
  }

  switch (request.action) {
  case ble_transfer::Action::PrepareFirmwareMaintenance: {
#if defined(WAVESHARE_AMOLED_175) || defined(WAVESHARE_AMOLED_206)
    const boot_diagnostics::Snapshot boot = boot_diagnostics::snapshot();
    const firmware_update::FirmwareUpdateStatus firmware =
        firmwareUpdateHttp.status();
    const device_transfer::HttpTransferStatus transfer =
        deviceTransferHttp.status();
    if (firmware_maintenance::active()) {
      deviceTransferHttp.setLastError(
          "already_in_firmware_maintenance",
          "device is already running in firmware maintenance");
    } else if (!boot.ready || boot.safeMode || boot.firmwareMaintenance) {
      deviceTransferHttp.setLastError(
          "normal_boot_not_ready",
          "normal application readiness is required before maintenance");
    } else if (workout_telemetry_runtime::isWorkoutActive()) {
      deviceTransferHttp.setLastError(
          "workout_active",
          "end the active workout before installing firmware");
    } else if (mapTransferHttp.activationSnapshot().running) {
      deviceTransferHttp.setLastError(
          "map_activation_active",
          "wait for map activation to finish before installing firmware");
    } else if (transfer.enabled ||
               diagnosticsSessionStartInProgress.load(
                   std::memory_order_acquire)) {
      deviceTransferHttp.setLastError(
          "transfer_busy",
          "finish the active device transfer before installing firmware");
    } else if (!firmware_update::metadata_compatibility::allowsReader(UINT32_MAX)) {
      deviceTransferHttp.setLastError(
          "metadata_floor_unavailable", "resolve map metadata compatibility before firmware maintenance");
    } else if (!firmware.otaEligible) {
      deviceTransferHttp.setLastError(
          firmware.eligibilityCode,
          "a distinct inactive OTA partition is required");
    } else if (!firmware_maintenance::requestNextBoot(
                   boot.firmwareFingerprint)) {
      deviceTransferHttp.setLastError(
          "maintenance_request_failed",
          "firmware maintenance reboot could not be scheduled");
    } else {
      deviceTransferHttp.noteStatusChanged("reboot_pending");
      Serial.println(
          "BLE Device Transfer: firmware maintenance reboot accepted");
    }
#else
    deviceTransferHttp.setLastError(
        "firmware_maintenance_unsupported",
        "this hardware target does not support firmware maintenance");
#endif
    break;
  }
  case ble_transfer::Action::EnableMap: {
    const device_transfer::HttpTransferStatus transferStatus =
        deviceTransferHttp.status();
    if (transferStatus.enabled && !transferStatus.mode.empty() &&
        transferStatus.mode != "map") {
      mapTransferHttp.setLastError("transfer_busy",
                                   "another transfer mode is active");
      Serial.println("BLE Map Transfer: enter rejected, transfer is busy");
    } else if (transferStatus.enabled && transferStatus.mode == "map") {
      Serial.println("BLE Map Transfer: enter already applied");
      armMapSessionReady();
    } else if (mapTransferHttp.activationSnapshot().running) {
      mapTransferHttp.setLastError(
          "activation_busy", "map activation is still using map storage");
      Serial.println(
          "BLE Map Transfer: enter rejected, activation is still running");
    } else {
      mapStorageWork.request(map_status_work::Kind::Entry, ownerLink().recipient(), millis());
    }
    break;
  }
  case ble_transfer::Action::EnableFirmware: {
    const device_transfer::HttpTransferStatus transferStatus =
        deviceTransferHttp.status();
    if (transferStatus.enabled && !transferStatus.mode.empty() &&
        transferStatus.mode != "firmware") {
      firmwareUpdateHttp.setLastError("transfer_busy",
                                      "another transfer mode is active");
      Serial.println(
          "BLE Device Transfer: firmware enter rejected, transfer is busy");
    } else {
      const bool enabled = firmwareUpdateHttp.setEnabled(true);
      Serial.printf(
          "BLE Device Transfer: firmware enter applied, enabled=%d\n",
          enabled);
      if (!firmware_maintenance::active()) {
        (void)ride_diagnostics::record(
            enabled ? ride_diagnostics::Level::Info
                    : ride_diagnostics::Level::Warning,
            "transfer", "firmware_transfer_entered",
            enabled ? "{\"active\":true,\"mode\":\"firmware\"}"
                    : "{\"active\":false,\"mode\":\"firmware\"}");
      }
    }
    break;
  }
  case ble_transfer::Action::EnableDebug: {
    const device_transfer::HttpTransferStatus transferStatus =
        deviceTransferHttp.status();
    if (transferStatus.enabled && transferStatus.mode != "debug") {
      deviceTransferHttp.setLastError("transfer_busy",
                                      "another transfer mode is active");
      Serial.println(
          "BLE Device Transfer: debug enter rejected, transfer is busy");
    } else if (transferStatus.enabled && transferStatus.mode == "debug") {
      Serial.println("BLE Device Transfer: debug enter already applied");
    } else {
      const bool enabled = startRemoteDeviceDebugSession();
      Serial.printf("BLE Device Transfer: debug enter applied, enabled=%d\n",
                    enabled);
      (void)ride_diagnostics::record(
          enabled ? ride_diagnostics::Level::Info
                  : ride_diagnostics::Level::Warning,
          "transfer", "debug_transfer_entered",
          enabled ? "{\"active\":true,\"mode\":\"debug\"}"
                  : "{\"active\":false,\"mode\":\"debug\"}");
    }
    break;
  }
  case ble_transfer::Action::EnableDiagnostics: {
    const device_transfer::HttpTransferStatus transferStatus =
        deviceTransferHttp.status();
    if (!bleSessionSupportsRideDiagnostics.load(std::memory_order_acquire)) {
      deviceTransferHttp.setLastError(
          "ride_diagnostics_unsupported",
          "this firmware or client has no ride diagnostics capability");
      Serial.println("BLE Device Transfer: diagnostics unsupported");
    } else if (transferStatus.enabled && transferStatus.mode != "diagnostics") {
      deviceTransferHttp.setLastError("transfer_busy",
                                      "another transfer mode is active");
      Serial.println(
          "BLE Device Transfer: diagnostics enter rejected, transfer is busy");
    } else if (transferStatus.enabled && transferStatus.mode == "diagnostics") {
      Serial.println("BLE Device Transfer: diagnostics enter already applied");
    } else if (!startDiagnosticsSessionAsync()) {
      deviceTransferHttp.setLastError(
          "diagnostics_seal_failed",
          "device diagnostics could not start the storage checkpoint task");
      Serial.println(
          "BLE Device Transfer: diagnostics enter rejected, task unavailable");
    } else {
      Serial.println(
          "BLE Device Transfer: diagnostics enter preparing asynchronously");
    }
    break;
  }
  case ble_transfer::Action::PrepareTlsIdentity: {
    const bool prepared = deviceTransferHttp.prepareTlsIdentityRotation();
    if (!prepared) {
      deviceTransferHttp.setLastError(
          "tls_rotation_prepare",
          "TLS identity rotation could not be prepared while transfer is active");
    }
    Serial.printf("BLE Device Transfer: TLS rotation prepare applied=%d\n",
                  prepared);
    break;
  }
  case ble_transfer::Action::CommitTlsIdentity: {
    const std::string fingerprint =
        pendingTlsRotationFingerprintSnapshot();
    const bool committed = deviceTransferHttp.commitTlsIdentityRotation(
        fingerprint);
    if (!committed) {
      deviceTransferHttp.setLastError(
          "tls_rotation_commit",
          "TLS identity rotation fingerprint did not match pending identity");
    }
    Serial.printf("BLE Device Transfer: TLS rotation commit applied=%d\n",
                  committed);
    break;
  }
  case ble_transfer::Action::CancelTlsIdentity: {
    const bool cancelled = deviceTransferHttp.cancelTlsIdentityRotation();
    if (!cancelled) {
      deviceTransferHttp.setLastError(
          "tls_rotation_cancel",
          "TLS identity rotation could not be cancelled");
    }
    Serial.printf("BLE Device Transfer: TLS rotation cancel applied=%d\n",
                  cancelled);
    break;
  }
  case ble_transfer::Action::DisableMap: {
    bool disabled = true;
    if (deviceTransferHttp.status().mode == "map") {
      disabled = mapTransferHttp.setEnabled(false);
    }
    Serial.printf("BLE Map Transfer: exit applied, disabled=%d\n", disabled);
    (void)ride_diagnostics::record(
        disabled ? ride_diagnostics::Level::Info
                 : ride_diagnostics::Level::Warning,
        "map", "transfer_exited",
        disabled ? "{\"active\":false}" : "{\"active\":true}");
    break;
  }
  case ble_transfer::Action::DisableAll: {
    cancelDiagnosticsSessionStart();
    const bool disabled = stopActiveDeviceTransfer();
    if (firmware_maintenance::active() && disabled &&
        !firmware_maintenance::exitRequested()) {
      (void)ride_diagnostics::record(ride_diagnostics::Level::Warning,
                                     "maintenance", "exit_ble_command", "{}");
      firmware_maintenance::requestExit();
    }
    Serial.printf("BLE Device Transfer: exit applied, disabled=%d\n",
                  disabled);
    if (!firmware_maintenance::active()) {
      (void)ride_diagnostics::record(
          disabled ? ride_diagnostics::Level::Info
                   : ride_diagnostics::Level::Warning,
          "transfer", "transfer_exited",
          disabled ? "{\"active\":false}" : "{\"active\":true}");
    }
    break;
  }
  case ble_transfer::Action::DisableOnBleDisconnect: {
    // This action is consumed into Request::disconnectCleanup by merge().
    break;
  }
  case ble_transfer::Action::None:
    break;
  }

  // A disable is applied once. Only its response is owed after retirement.
  if (deviceTransferHttp.workerRetiring()) {
    pendingTransferControl.defer({ble_transfer::Action::None, request.notifications});
    return;
  }

  // pumpPendingMapSessionReady answers statuses held here.
  const bool holdStatus = mapStorageWork.entering() || mapSessionStartHoldsStatus();
  if (!holdStatus && (request.notifications & ble_transfer::NotifyMap)) {
    requestMapStatus();
  }
  if (!holdStatus && (request.notifications & ble_transfer::NotifyGeneric)) {
    // A status poll must finish any in-flight DSTC stream. The iPhone polls
    // once per second while entering transfer mode; restarting a multi-chunk
    // response on each poll can prevent it from ever receiving a complete
    // token-bearing DSTS snapshot under BLE notification backpressure. Mode
    // changes and disconnects reset the stream above at their auth boundary.
    notifyGenericTransferStatus(mapTransferStatusCharacteristic);
  }
  if (request.notifications & ble_transfer::NotifyRendererDiagnostics) {
    notifyRendererDiagnosticsStatus(mapTransferStatusCharacteristic);
  }
}

static void notifyDeviceCapabilities(NimBLECharacteristic *pChar,
                                     bool includePowerButtonConfig,
                                     uint8_t clientVersion, const Link &target) {
  const bool owner = target.role == LinkRole::Owner;
  if (pChar == nullptr) {
    pChar = mapTransferStatusCharacteristic;
  }
  if (pChar == nullptr) {
    return;
  }

  const bool speakerAvailable = waveshare_board::speaker::isAvailable();
  const bool powerButtonHonkAvailable =
      waveshare_board::speaker::isPowerButtonHonkAvailable();
  constexpr size_t capacity = supportsNavigationMotion
      ? device_capabilities_protocol::CAP2_MAX_BYTES_WITH_NAVIGATION_BATTERY_SAVING
      : device_capabilities_protocol::CAP2_MAX_BYTES;
  uint8_t response[capacity] = {
      'C', 'A', 'P', 'S',
      static_cast<uint8_t>(
          waveshare_board::speaker::capabilityFlags(
              speakerAvailable, powerButtonHonkAvailable,
              powerButtonHonkAvailable) |
          map_profile_protocol::CAPABILITY_MASK |
          CAPABILITY_EXTENDED_MAP_VISIBILITY |
          CAPABILITY_BATTERY_STATUS_SCREEN |
          destination_picker_protocol::CAPABILITY_MASK |
          workout_telemetry_protocol::CAPABILITY_MASK),
  };
  size_t responseSize = 5;
  waveshare_board::speaker::PowerButtonHonkConfig config{};
  uint8_t powerPayload[
      waveshare_board::speaker::POWER_BUTTON_HONK_PAYLOAD_SIZE]{};
  uint8_t screenConfigurationTLV[
      2 + screen_configuration_protocol::CAPABILITIES_TLV_VALUE_BYTES]{};
  std::size_t screenConfigurationTLVLength = 0;
  if (includePowerButtonConfig && powerButtonHonkAvailable) {
    if (!waveshare_board::speaker::getPowerButtonHonkConfig(config) ||
        !waveshare_board::speaker::encodePowerButtonHonkPayload(
            config, powerPayload,
            waveshare_board::speaker::POWER_BUTTON_HONK_PAYLOAD_SIZE)) {
      Serial.println("BLE Capabilities: PWR config unavailable; retry required");
      return;
    }
  }
  const bool useCap2 =
      clientVersion >= device_capabilities_protocol::CAP2_CLIENT_VERSION;
  const uint8_t extendedCapabilityFlags = board_traits::epaper ? 0 :
      map_profile_protocol::extendedCapabilityFlagsForClient(clientVersion);
  if (useCap2) {
    bool scopedWatchControllerReady = false;
    if (deviceOwnershipReady &&
        (deviceOwnershipMutex == nullptr ||
         xSemaphoreTake(deviceOwnershipMutex, pdMS_TO_TICKS(100)) !=
             pdTRUE)) {
      Serial.println(
          "BLE Capabilities: ownership state unavailable; retry required");
      return;
    }
    if (deviceOwnershipReady) {
      scopedWatchControllerReady =
          deviceOwnership.watchControllerSubsystemReady();
      xSemaphoreGive(deviceOwnershipMutex);
    }
    uint32_t featureFlags =
        static_cast<uint32_t>(response[4]) |
        device_capabilities_protocol::STREET_LABELS_FEATURE |
        device_capabilities_protocol::BIRDS_EYE_MAP_NAVIGATION_FEATURE |
        device_capabilities_protocol::BIRDS_EYE_PERSPECTIVE_FEATURE |
        device_capabilities_protocol::BIRDS_EYE_STRONGER_PERSPECTIVE_FEATURE |
        device_capabilities_protocol::OSM_3D_BUILDINGS_FEATURE;
    if (device_capabilities_protocol::supportsMapNavigationOrientation(
            clientVersion, map_profile_protocol::STABLE_CAMERA_ENABLED)) {
      featureFlags |= device_capabilities_protocol::MAP_NAVIGATION_ORIENTATION_FEATURE;
    }
    if (clientVersion >= device_capabilities_protocol::
                             AUTOMATIC_DISPLAY_OFF_CLIENT_VERSION) {
      featureFlags |=
          device_capabilities_protocol::AUTOMATIC_DISPLAY_OFF_FEATURE;
    }
    if (clientVersion >= device_capabilities_protocol::
                             DISPLAY_INACTIVITY_TIMEOUTS_CLIENT_VERSION) {
      featureFlags |=
          device_capabilities_protocol::DISPLAY_INACTIVITY_TIMEOUTS_FEATURE;
    }
    if (clientVersion >= device_capabilities_protocol::
                             EXPLICIT_INVALID_GPS_HEADING_CLIENT_VERSION) {
      featureFlags |= device_capabilities_protocol::
          EXPLICIT_INVALID_GPS_HEADING_FEATURE;
    }
    if (scopedWatchControllerReady &&
        clientVersion >= device_capabilities_protocol::
                             SCOPED_WATCH_CONTROLLER_CLIENT_VERSION) {
      featureFlags |=
          device_capabilities_protocol::SCOPED_WATCH_CONTROLLER_FEATURE;
    }
#if defined(RIDE_AUTOMATION_INTERNAL_CONTROL)
    if (clientVersion >= device_capabilities_protocol::
                             RIDE_AUTOMATION_V2_CLIENT_VERSION) {
      featureFlags |=
          device_capabilities_protocol::RIDE_AUTOMATION_V2_FEATURE;
    }
    if (clientVersion >= device_capabilities_protocol::
                             WATCH_GPS_MOTION_EVIDENCE_V1_CLIENT_VERSION) {
      featureFlags |= device_capabilities_protocol::
          WATCH_GPS_MOTION_EVIDENCE_V1_FEATURE;
    }
#endif
#if DEVICE_REMOTE_DEBUG
    if (deviceDebugHttp.initialized() &&
        clientVersion >= device_capabilities_protocol::
                             REMOTE_DEVICE_DEBUG_CLIENT_VERSION) {
      featureFlags |=
          device_capabilities_protocol::REMOTE_DEVICE_DEBUG_FEATURE;
    }
#endif
    if (clientVersion >= device_capabilities_protocol::
                             GPS_POSITION_QUALITY_V1_CLIENT_VERSION) {
      featureFlags |=
          device_capabilities_protocol::GPS_POSITION_QUALITY_V1_FEATURE;
    }
#if FIRMWARE_DIAGNOSTICS
    if (clientVersion >= device_capabilities_protocol::
                             RENDERER_DIAGNOSTICS_CLIENT_VERSION) {
      featureFlags |=
          device_capabilities_protocol::RENDERER_DIAGNOSTICS_FEATURE;
    }
    if (clientVersion >= device_capabilities_protocol::
                             RENDERER_BENCHMARK_SAMPLE_CLIENT_VERSION) {
      featureFlags |= device_capabilities_protocol::
          RENDERER_BENCHMARK_SAMPLE_FEATURE;
    }
#endif
#if PERSISTENT_RIDE_DIAGNOSTICS
    if (clientVersion >= device_capabilities_protocol::
                             RIDE_DIAGNOSTICS_CLIENT_VERSION) {
      featureFlags |= device_capabilities_protocol::RIDE_DIAGNOSTICS_FEATURE;
    }
#if defined(DETAILED_RIDE_DIAGNOSTICS) && DETAILED_RIDE_DIAGNOSTICS
    if (clientVersion >= device_capabilities_protocol::
                             DETAILED_RIDE_DIAGNOSTICS_CLIENT_VERSION) {
      featureFlags |=
          device_capabilities_protocol::DETAILED_RIDE_DIAGNOSTICS_FEATURE;
    }
#endif
#endif
    if (clientVersion >= device_capabilities_protocol::
                             RIDE_DELIVERY_ACK_CLIENT_VERSION) {
      featureFlags |=
          device_capabilities_protocol::RIDE_DELIVERY_ACK_FEATURE;
    }
    if (world_radio_config::supportsClient(clientVersion)) {
      featureFlags |= device_capabilities_protocol::WORLD_RADIO_FEATURE;
    }
    if (owner && screen_configuration::isReady() &&
        screenConfigurationCharacteristic != nullptr &&
        clientVersion >= device_capabilities_protocol::
                             SCREEN_CONFIGURATION_CLIENT_VERSION) {
      screenConfigurationTLVLength =
          screen_configuration_protocol::encodeCapabilitiesTLV(
              screenConfigurationTLV, sizeof(screenConfigurationTLV),
              BICINO_TWO_LINK && !firmware_maintenance::active() &&
                  clientVersion >= device_capabilities_protocol::TWO_LINK_CLIENT_VERSION);
      if (screenConfigurationTLVLength != 0) {
        featureFlags |=
            device_capabilities_protocol::SCREEN_CONFIGURATION_FEATURE;
      }
    }
    if (workout_zones::ENABLED && clientVersion >=
        ride_ble_protocol_generated::WORKOUT_ZONES_V1_MINIMUM_CLIENT_VERSION) {
      featureFlags |= ride_ble_protocol_generated::WORKOUT_ZONES_V1_FEATURE;
    }
    if (clientVersion >=
        device_capabilities_protocol::TOPOGRAPHIC_CONTOURS_CLIENT_VERSION) {
      featureFlags |=
          device_capabilities_protocol::TOPOGRAPHIC_CONTOURS_FEATURE;
    }
    const bool supportsGroup =
        target.mtu >= 150 &&
        clientVersion >= ride_ble_protocol_generated::EXTENDED_GROUP_RIDERS_V1_MINIMUM_CLIENT_VERSION &&
        social_riders::ready();
    if (owner) bleSessionSupportsGroupRiders.store(supportsGroup, std::memory_order_release);
    // The persisted friend-marker size applies whenever friends can be drawn,
    // including before this session's relay starts.
    const bool supportsFriendMarkerScale = social_riders::ENABLED &&
        clientVersion >= ride_ble_protocol_generated::EXTENDED_FRIEND_MARKER_SCALE_V1_MINIMUM_CLIENT_VERSION &&
        social_riders::ready();
    // Profile chunks need room for the 22-byte protected envelope plus a
    // useful payload; the PSRAM session must exist before advertising.
    const bool supportsRouteElevation =
        route_elevation_config::supportsClient(clientVersion) &&
        target.mtu >= 100 &&
        route_elevation_runtime::ready();
    if (owner) bleSessionSupportsRouteElevation.store(supportsRouteElevation, std::memory_order_release);
    uint32_t extendedFeatureFlags =
        (supportsGroup ? ride_ble_protocol_generated::EXTENDED_GROUP_RIDERS_V1_FEATURE : 0) |
        (supportsFriendMarkerScale
             ? ride_ble_protocol_generated::EXTENDED_FRIEND_MARKER_SCALE_V1_FEATURE : 0) |
        (supportsRouteElevation
             ? ride_ble_protocol_generated::EXTENDED_ROUTE_ELEVATION_V1_FEATURE : 0);
    if (map_profile_protocol::VISIBILITY_TERRAIN != 0 && clientVersion >=
        ride_ble_protocol_generated::TERRAIN_EXPERIMENTS_MINIMUM_CLIENT_VERSION)
      featureFlags |= ride_ble_protocol_generated::TERRAIN_EXPERIMENTS_FEATURE;
    if ((featureFlags & ride_ble_protocol_generated::TERRAIN_EXPERIMENTS_FEATURE) &&
        clientVersion >= ride_ble_protocol_generated::EXTENDED_FINE_HILLSHADE_MINIMUM_CLIENT_VERSION)
      extendedFeatureFlags |= ride_ble_protocol_generated::EXTENDED_FINE_HILLSHADE_FEATURE;
    if ((featureFlags & ride_ble_protocol_generated::TERRAIN_EXPERIMENTS_FEATURE) &&
        (featureFlags & device_capabilities_protocol::SCREEN_CONFIGURATION_FEATURE) &&
        clientVersion >= ride_ble_protocol_generated::EXTENDED_NAVIGATION_TERRAIN_3D_MINIMUM_CLIENT_VERSION)
      extendedFeatureFlags |= ride_ble_protocol_generated::EXTENDED_NAVIGATION_TERRAIN_3D_FEATURE;
    if (device_capabilities_protocol::supportsMapNavigationStreetName(
            clientVersion, (featureFlags & device_capabilities_protocol::
                                                SCREEN_CONFIGURATION_FEATURE) != 0))
      extendedFeatureFlags |=
          ride_ble_protocol_generated::EXTENDED_MAP_NAVIGATION_STREET_NAME_FEATURE;
    if (supportsScreenMapDetails(clientVersion,
            (featureFlags & device_capabilities_protocol::SCREEN_CONFIGURATION_FEATURE) != 0))
      extendedFeatureFlags |= ride_ble_protocol_generated::EXTENDED_MAP_3D_DETAILS_FEATURE;
    if (device_capabilities_protocol::supportsMapNavigationGuidanceSize(
            clientVersion, (featureFlags & device_capabilities_protocol::
                                                SCREEN_CONFIGURATION_FEATURE) != 0))
      extendedFeatureFlags |=
          ride_ble_protocol_generated::EXTENDED_MAP_NAVIGATION_GUIDANCE_SIZE_FEATURE;
    if (device_capabilities_protocol::supportsMapPois(
            clientVersion, map_profile_protocol::POIS_RUNTIME_ENABLED,
            (featureFlags & device_capabilities_protocol::
                                SCREEN_CONFIGURATION_FEATURE) != 0)) {
      extendedFeatureFlags |= device_capabilities_protocol::MAP_POIS_FEATURE;
    }
    const bool includeDisplay = clientVersion >=
        ride_ble_protocol_generated::
            EXTENDED_BOARD_DISPLAY_METADATA_MINIMUM_CLIENT_VERSION;
    const uint8_t displayMetadata[] = {
        ride_ble_protocol_generated::BOARD_DISPLAY_VERSION,
        uint8_t(board_traits::epaper ? 2 : 1),
        uint8_t(board_traits::touch ? 3 : 1),
        uint8_t(board_traits::width), uint8_t(board_traits::width >> 8),
        uint8_t(board_traits::height), uint8_t(board_traits::height >> 8),
        uint8_t(board_traits::epaper ? 0 : 29)};
    if (includeDisplay)
      extendedFeatureFlags |=
          ride_ble_protocol_generated::EXTENDED_BOARD_DISPLAY_METADATA_FEATURE;
    const bool includePositionSource = clientVersion >=
        ride_ble_protocol_generated::
            EXTENDED_POSITION_SOURCE_METADATA_MINIMUM_CLIENT_VERSION;
    const uint8_t positionSourceMetadata[] = {
        ride_ble_protocol_generated::POSITION_SOURCE_VERSION,
        position_source::sourceFlags(), position_source::moduleCode(), 0};
    if (includePositionSource)
      extendedFeatureFlags |= ride_ble_protocol_generated::
          EXTENDED_POSITION_SOURCE_METADATA_FEATURE;
    if (device_capabilities_protocol::supportsScreenActivation(
            clientVersion,
            device_capabilities_protocol::SCREEN_ACTIVATION_ENABLED,
            (featureFlags &
             device_capabilities_protocol::SCREEN_CONFIGURATION_FEATURE) != 0))
      extendedFeatureFlags |=
          ride_ble_protocol_generated::EXTENDED_SCREEN_ACTIVATION_V1_FEATURE;
    const bool supportsReferenceTrack =
        device_capabilities_protocol::supportsRouteReferenceTrack(
            clientVersion,
            device_capabilities_protocol::ROUTE_REFERENCE_TRACK_ENABLED,
            target.mtu);
    if (owner) bleSessionSupportsRouteReferenceTrack.store(supportsReferenceTrack,
                                                std::memory_order_release);
    if (supportsReferenceTrack)
      extendedFeatureFlags |= ride_ble_protocol_generated::
          EXTENDED_ROUTE_REFERENCE_TRACK_V1_FEATURE;
    if (BICINO_EXPLICIT_LEASE && clientVersion >=
        device_capabilities_protocol::EXPLICIT_LEASE_CLIENT_VERSION)
      extendedFeatureFlags |= ride_ble_protocol_generated::EXTENDED_EXPLICIT_LEASE_FEATURE;
    if (owner && BICINO_TWO_LINK && !firmware_maintenance::active() &&
        clientVersion >= device_capabilities_protocol::TWO_LINK_CLIENT_VERSION)
      extendedFeatureFlags |= ride_ble_protocol_generated::EXTENDED_MUSIC_LIFECYCLE_FEATURE;
    const bool includeLanguage =
        device_capabilities_protocol::supportsDeviceLanguage(clientVersion);
    uint8_t languageRecord[
        ride_ble_protocol_generated::DEVICE_LANGUAGE_PAYLOAD_BYTES]{};
    if (includeLanguage) {
      const device_language_setting::Record language =
          device_language_setting::currentRecord();
      if (!device_capabilities_protocol::encodeDeviceLanguageRecord(
              language.availableLanguages, language.activeLanguage,
              language.letterSet, languageRecord, sizeof(languageRecord))) {
        Serial.println("BLE Capabilities: language record encoding failed");
        return;
      }
      extendedFeatureFlags |=
          ride_ble_protocol_generated::EXTENDED_DEVICE_LANGUAGE_V1_FEATURE;
    }
    if (board_traits::epaper) {
      // Last, so no feature computed above can reach the one-bit renderer.
      featureFlags &=
          ~device_capabilities_protocol::epaper_policy::UNSUPPORTED_FEATURES;
      extendedFeatureFlags &= ~device_capabilities_protocol::epaper_policy::
          UNSUPPORTED_EXTENDED_FEATURES;
    }
    const bool batterySaving = mapNavigationBatterySavingEnabled();
    const uint8_t mapTheme = static_cast<uint8_t>(mapRenderSettings.mapTheme);
    responseSize = device_capabilities_protocol::encodeCap2(
        featureFlags, powerPayload,
        includePowerButtonConfig && powerButtonHonkAvailable, response,
        sizeof(response), screenConfigurationTLV,
        screenConfigurationTLVLength, extendedFeatureFlags,
        includeDisplay ? displayMetadata : nullptr,
        includePositionSource ? positionSourceMetadata : nullptr,
        supportsNavigationMotion ? &batterySaving : nullptr,
        includeLanguage ? languageRecord : nullptr,
        map_visual_style::kSupportsThemes ? &mapTheme : nullptr);
    if (responseSize == 0) {
      Serial.println("BLE Capabilities: CAP2 encoding failed");
      return;
    }
  } else {
    if (includePowerButtonConfig && powerButtonHonkAvailable) {
      memcpy(response + responseSize, powerPayload, sizeof(powerPayload));
      responseSize += sizeof(powerPayload);
    }
    if (extendedCapabilityFlags != 0) {
      response[responseSize++] = extendedCapabilityFlags;
    }
  }
  if (notifyAuthenticatedPayloadResult(
          pChar, device_ownership::AuthenticatedChannel::Navigation,
          response, responseSize, {}, NotificationKind::Control,
          target.recipient()) != AuthenticatedNotifyResult::Queued) {
    Serial.println("BLE Capabilities: protected notification failed");
    return;
  }
  Serial.printf(
      "BLE Capabilities: notified schema=%s config=%d extended=0x%02X\n",
      useCap2 ? "CAP2" : "CAPS",
      includePowerButtonConfig && powerButtonHonkAvailable ? 1 : 0,
      useCap2 ? 0 : extendedCapabilityFlags);
}

static void notifyPowerButtonHonkStatus(
    NimBLECharacteristic *pChar,
    const waveshare_board::speaker::PowerButtonHonkCommand &command,
    bool applied) {
  if (pChar == nullptr) {
    pChar = mapTransferStatusCharacteristic;
  }
  if (pChar == nullptr) {
    return;
  }

  uint8_t response[waveshare_board::speaker::POWER_BUTTON_HONK_STATUS_SIZE]{};
  const size_t responseSize =
      waveshare_board::speaker::powerButtonHonkStatusSize(command);
  if (!waveshare_board::speaker::encodePowerButtonHonkStatus(
          command, applied, response, responseSize)) {
    return;
  }
  if (!notifyAuthenticatedNavigation(pChar, response, responseSize)) {
    Serial.println("BLE Sound: protected PWR status notification failed");
    return;
  }
  Serial.printf("BLE Sound: PWR honk apply status notified success=%d\n",
                applied ? 1 : 0);
}

static bool handleDeviceCapabilitiesCommand(const std::string &value,
                                            NimBLECharacteristic *pChar,
                                            const char *authLabel) {
  if (!hasPrefix(value, "CAPS")) {
    return false;
  }
  if (requireAuthenticated(authLabel)) {
    const uint8_t clientVersion =
        value.length() == 5 ? static_cast<uint8_t>(value[4]) : 0;
    const bool includePowerButtonConfig =
        clientVersion >= 1;
    bleSessionSupportsStreetLabels =
        clientVersion >= device_capabilities_protocol::CAP2_CLIENT_VERSION;
    bleSessionSupports3DBuildings = bleSessionSupportsStreetLabels;
    bleSessionSupportsMapNavigationOrientation =
        device_capabilities_protocol::supportsMapNavigationOrientation(
            clientVersion, map_profile_protocol::STABLE_CAMERA_ENABLED);
    const bool supportsZones = workout_zones::ENABLED && clientVersion >=
        ride_ble_protocol_generated::WORKOUT_ZONES_V1_MINIMUM_CLIENT_VERSION;
    bleSessionSupportsWorkoutZones.store(supportsZones, std::memory_order_release);
    bleSessionSupportsRideDeliveryAck.store(
        clientVersion >=
            device_capabilities_protocol::RIDE_DELIVERY_ACK_CLIENT_VERSION,
        std::memory_order_release);
#if defined(FIRMWARE_DIAGNOSTICS) && FIRMWARE_DIAGNOSTICS
    bleSessionSupportsWorldRadio.store(
        world_radio_config::supportsClient(clientVersion),
        std::memory_order_release);
#endif
    bleSessionSupportsExplicitInvalidGpsHeading.store(
        clientVersion >=
            device_capabilities_protocol::EXPLICIT_INVALID_GPS_HEADING_CLIENT_VERSION,
        std::memory_order_release);
#if FIRMWARE_DIAGNOSTICS
    bleSessionSupportsRendererDiagnostics.store(
        clientVersion >= device_capabilities_protocol::
                             RENDERER_DIAGNOSTICS_CLIENT_VERSION,
        std::memory_order_release);
    bleSessionSupportsRendererBenchmarkSample.store(
        clientVersion >= device_capabilities_protocol::
                             RENDERER_BENCHMARK_SAMPLE_CLIENT_VERSION,
        std::memory_order_release);
#else
    bleSessionSupportsRendererDiagnostics.store(false,
                                                std::memory_order_release);
    bleSessionSupportsRendererBenchmarkSample.store(
        false, std::memory_order_release);
    bleSessionSupportsRideDiagnostics.store(false,
                                            std::memory_order_release);
#endif
#if PERSISTENT_RIDE_DIAGNOSTICS
    bleSessionSupportsRideDiagnostics.store(
        clientVersion >= device_capabilities_protocol::
                          RIDE_DIAGNOSTICS_CLIENT_VERSION,
        std::memory_order_release);
#else
    bleSessionSupportsRideDiagnostics.store(false,
                                            std::memory_order_release);
#endif
    notifyDeviceCapabilities(pChar, includePowerButtonConfig, clientVersion, ownerLink());
  }
  return true;
}

static bool commitDestinationCatalog(const std::string &json) {
  JsonDocument document;
  const DeserializationError error = deserializeJson(document, json);
  if (error) {
    Serial.printf("BLE Destination: rejected catalog JSON: %s\n",
                  error.c_str());
    return false;
  }
  if (!document["version"].is<uint8_t>() ||
      document["version"].as<uint8_t>() !=
          destination_picker_protocol::CATALOG_VERSION ||
      !document["generation"].is<uint32_t>() ||
      document["generation"].as<uint32_t>() == 0 ||
      !document["items"].is<JsonArrayConst>()) {
    Serial.println("BLE Destination: rejected catalog envelope");
    return false;
  }

  const JsonArrayConst items = document["items"].as<JsonArrayConst>();
  if (items.size() > destination_picker_protocol::MAX_ITEMS) {
    Serial.println("BLE Destination: rejected oversized catalog");
    return false;
  }

  DestinationCatalogSnapshot candidate{};
  candidate.generation = document["generation"].as<uint32_t>();
  bool sawRecent = false;
  uint8_t favoriteCount = 0;
  uint8_t recentCount = 0;
  for (JsonVariantConst entryVariant : items) {
    if (!entryVariant.is<JsonObjectConst>()) {
      Serial.println("BLE Destination: rejected non-object item");
      return false;
    }
    const JsonObjectConst entry = entryVariant.as<JsonObjectConst>();
    if (!entry["token"].is<uint16_t>() ||
        !entry["kind"].is<const char *>() ||
        !entry["label"].is<const char *>()) {
      Serial.println("BLE Destination: rejected malformed item");
      return false;
    }

    DeviceDestination item{};
    item.token = entry["token"].as<uint16_t>();
    const JsonString kindString = entry["kind"].as<JsonString>();
    const JsonString labelString = entry["label"].as<JsonString>();
    const char *kind = kindString.c_str();
    const char *label = labelString.c_str();
    const size_t labelLength = labelString.size();
    if (item.token == 0 || labelLength == 0 ||
        labelLength > destination_picker_protocol::MAX_LABEL_BYTES ||
        memchr(label, '\0', labelLength) != nullptr ||
        !destination_picker_protocol::isValidUtf8(label, labelLength)) {
      Serial.println("BLE Destination: rejected invalid token or label");
      return false;
    }
    for (uint8_t i = 0; i < candidate.count; i++) {
      if (candidate.items[i].token == item.token) {
        Serial.println("BLE Destination: rejected duplicate token");
        return false;
      }
    }

    if (kindString.size() == 8 && memcmp(kind, "favorite", 8) == 0) {
      if (sawRecent || ++favoriteCount >
                           destination_picker_protocol::MAX_FAVORITES) {
        Serial.println("BLE Destination: rejected favorite ordering/count");
        return false;
      }
      item.kind = DestinationKind::Favorite;
    } else if (kindString.size() == 6 && memcmp(kind, "recent", 6) == 0) {
      sawRecent = true;
      if (++recentCount > destination_picker_protocol::MAX_RECENTS) {
        Serial.println("BLE Destination: rejected recent count");
        return false;
      }
      item.kind = DestinationKind::Recent;
    } else {
      Serial.println("BLE Destination: rejected unknown item kind");
      return false;
    }
    memcpy(item.label, label, labelLength);
    item.label[labelLength] = '\0';
    candidate.items[candidate.count++] = item;
  }

  portENTER_CRITICAL(&destinationPickerMux);
  candidate.revision = destinationCatalog.revision + 1;
  destinationCatalog = candidate;
  portEXIT_CRITICAL(&destinationPickerMux);
  ui_scheduler::notify(ui_scheduler::WakeReason::Ble);
  Serial.printf("BLE Destination: committed generation=%lu items=%u\n",
                (unsigned long)candidate.generation, candidate.count);
  return true;
}

static bool handleDestinationPickerPayload(const std::string &value,
                                           const char *authLabel) {
  if (hasPrefix(value, "DLST")) {
    if (!requireAuthenticated(authLabel)) {
      return true;
    }
    if (destinationCatalogReassemblerMutex == nullptr ||
        xSemaphoreTake(destinationCatalogReassemblerMutex,
                       pdMS_TO_TICKS(100)) != pdTRUE) {
      Serial.println("BLE Destination: catalog reassembler unavailable");
      return true;
    }
    const auto result = destinationCatalogReassembler.consume(
        reinterpret_cast<const uint8_t *>(value.data()), value.size(),
        millis());
    std::string catalogJson;
    if (result == destination_picker_protocol::ChunkResult::Complete) {
      catalogJson = destinationCatalogReassembler.payload();
      destinationCatalogReassembler.reset();
    }
    xSemaphoreGive(destinationCatalogReassemblerMutex);
    if (result == destination_picker_protocol::ChunkResult::Rejected) {
      Serial.println("BLE Destination: rejected catalog chunk");
      return true;
    }
    if (result == destination_picker_protocol::ChunkResult::Complete) {
      (void)commitDestinationCatalog(catalogJson);
    }
    return true;
  }

  if (!hasPrefix(value, "DNST")) {
    return false;
  }
  if (!requireAuthenticated(authLabel)) {
    return true;
  }
  if (value.size() < 11) {
    Serial.println("BLE Destination: rejected short status");
    return true;
  }
  const uint8_t *data = reinterpret_cast<const uint8_t *>(value.data());
  const uint32_t generation =
      destination_picker_protocol::readUInt32LE(data + 4);
  const uint16_t token = destination_picker_protocol::readUInt16LE(data + 8);
  const auto code = static_cast<DestinationPickerStatusCode>(data[10]);
  if (code < DestinationPickerStatusCode::Calculating ||
      code > DestinationPickerStatusCode::Stale) {
    Serial.println("BLE Destination: rejected unknown status");
    return true;
  }

  // The device shows its own sentence for the state, in its own language;
  // the phone's message after byte 11 is ignored (docs/ble-protocol.md).
  i18n::Text message = i18n::Text::NavigationCouldNotStart;
  switch (code) {
  case DestinationPickerStatusCode::Calculating:
    message = i18n::Text::NavigationStarting;
    break;
  case DestinationPickerStatusCode::Started:
    message = i18n::Text::NavigationStarted;
    break;
  case DestinationPickerStatusCode::Stale:
    message = i18n::Text::NavigationDestinationListChanged;
    break;
  case DestinationPickerStatusCode::Failed:
  default:
    break;
  }
  if (!applyDestinationResponseIfPending(code, generation, token, message)) {
    Serial.println("BLE Destination: ignored status for inactive request");
    return true;
  }
  Serial.printf("BLE Destination: status=%u generation=%lu token=%u\n",
                static_cast<unsigned>(code), (unsigned long)generation, token);
  return true;
}

static void handleMapTransferControlPayload(const uint8_t *data, size_t len,
                                            NimBLECharacteristic *) {
  std::string command;
  if (data != nullptr && len > 0) {
    command.assign(reinterpret_cast<const char *>(data), len);
    command = trimAscii(command);
  }

  if (command == "enter") {
    queueTransferControl(ble_transfer::Action::EnableMap,
                         ble_transfer::NotifyMap);
    Serial.println("BLE Map Transfer: enter queued");
    return;
  }

  if (command == "exit") {
    queueTransferControl(ble_transfer::Action::DisableMap,
                         ble_transfer::NotifyMap);
    Serial.println("BLE Map Transfer: exit queued");
    return;
  }

  if (command.compare(0, 13, "library-page|") == 0) {
    const auto offset = command.substr(13);
    if (!offset.empty() && offset.size() <= 2 &&
        std::all_of(offset.begin(), offset.end(), [](char c) { return c >= '0' && c <= '9'; }))
      (void)mapTransferHttp.requestMapLibraryPage(static_cast<size_t>(std::atoi(offset.c_str())));
    queueTransferControl(ble_transfer::Action::None, ble_transfer::NotifyMap);
    return;
  }

  if (command == "library" || command == "library-auto" || command == "library-manual") {
    const auto action = command == "library" ? "refresh" :
        (command == "library-auto" ? "auto" : "manual");
    if (!mapTransferHttp.requestMapLibrary(action))
      mapTransferHttp.setLastError("library_busy", "map library is busy");
    queueTransferControl(ble_transfer::Action::None, ble_transfer::NotifyMap);
    return;
  }
  const auto first = command.find('|');
  const auto second = first == std::string::npos ? std::string::npos : command.find('|', first + 1);
  const auto third = second == std::string::npos ? std::string::npos : command.find('|', second + 1);
  if (second != std::string::npos && (third == std::string::npos || command.find('|', third + 1) == std::string::npos) &&
      (command.substr(0, first) == "library-select" || command.substr(0, first) == "library-remove")) {
    const auto action = command.substr(0, first) == "library-select" ? "select" : "remove";
    if (!mapTransferHttp.requestMapLibrary(action,
        command.substr(first + 1, second - first - 1),
        command.substr(second + 1, third == std::string::npos ? std::string::npos : third - second - 1),
        third == std::string::npos ? "" : command.substr(third + 1)))
      mapTransferHttp.setLastError("library_busy", "map library command was not accepted");
    queueTransferControl(ble_transfer::Action::None, ble_transfer::NotifyMap);
    return;
  }

  Serial.printf("BLE Map Transfer: rejected unknown command '%s'\n",
                command.c_str());
  queueTransferControl(ble_transfer::Action::None,
                       ble_transfer::NotifyMap);
}

static void handleGenericTransferControlPayload(const uint8_t *data, size_t len,
                                                NimBLECharacteristic *) {
  device_transfer::LanCredentials lanCredentials;
  device_transfer::LanSessionMode lanMode =
      device_transfer::LanSessionMode::Debug;
  const device_transfer::LanCommandParseResult lanCommand =
      device_transfer::parseTransferLanCommand(data, len, lanMode,
                                               lanCredentials);
  if (lanCommand == device_transfer::LanCommandParseResult::Invalid) {
    deviceTransferHttp.clearPreferredNetwork();
    deviceTransferHttp.setLastError(
        "wifi_credentials",
        "LAN credentials must contain a 1-32 byte SSID and an empty or "
        "8-63 byte password");
    queueTransferControl(ble_transfer::Action::None,
                         ble_transfer::NotifyGeneric);
    Serial.println("BLE Device Transfer: rejected invalid LAN credentials");
    return;
  }
  if (lanCommand == device_transfer::LanCommandParseResult::Valid) {
    if (lanMode == device_transfer::LanSessionMode::Diagnostics) {
#if PERSISTENT_RIDE_DIAGNOSTICS
      if (!bleSessionSupportsRideDiagnostics.load(std::memory_order_acquire)) {
        deviceTransferHttp.setLastError(
            "ride_diagnostics_unsupported",
            "diagnostics capability was not negotiated");
        queueTransferControl(ble_transfer::Action::None,
                             ble_transfer::NotifyGeneric);
      } else if (!deviceTransferHttp.setPreferredNetwork(lanCredentials)) {
        deviceTransferHttp.setLastError(
            "wifi_credentials",
            "LAN credentials could not be applied to this diagnostics session");
        queueTransferControl(ble_transfer::Action::None,
                             ble_transfer::NotifyGeneric);
      } else {
        queueTransferControl(ble_transfer::Action::EnableDiagnostics,
                             ble_transfer::NotifyGeneric);
        Serial.println(
            "BLE Device Transfer: LAN-first diagnostics enter queued");
      }
#else
      deviceTransferHttp.setLastError(
          "ride_diagnostics_unsupported",
          "this firmware has no persistent ride diagnostics");
      queueTransferControl(ble_transfer::Action::None,
                           ble_transfer::NotifyGeneric);
#endif
      return;
    }
#if DEVICE_REMOTE_DEBUG
    if (!deviceDebugHttp.initialized()) {
      deviceTransferHttp.setLastError(
          "remote_debug_unavailable",
          "remote debug service did not initialize on this device");
      queueTransferControl(ble_transfer::Action::None,
                           ble_transfer::NotifyGeneric);
    } else if (!deviceTransferHttp.setPreferredNetwork(lanCredentials)) {
      deviceTransferHttp.setLastError(
          "wifi_credentials",
          "LAN credentials could not be applied to this debug session");
      queueTransferControl(ble_transfer::Action::None,
                           ble_transfer::NotifyGeneric);
    } else {
      queueTransferControl(ble_transfer::Action::EnableDebug,
                           ble_transfer::NotifyGeneric);
      Serial.println(
          "BLE Device Transfer: LAN-first debug enter queued");
    }
#else
    deviceTransferHttp.setLastError(
        "remote_debug_unsupported",
        "this firmware has no remote debug capability");
    queueTransferControl(ble_transfer::Action::None,
                         ble_transfer::NotifyGeneric);
#endif
    return;
  }

  std::string command;
  if (data != nullptr && len > 0) {
    command.assign(reinterpret_cast<const char *>(data), len);
    command = trimAscii(command);
  }

  if (command == "tls|prepare") {
    queueTlsRotationControl(ble_transfer::Action::PrepareTlsIdentity);
    Serial.println("BLE Device Transfer: TLS rotation prepare queued");
    return;
  }

  constexpr char kTlsCommitPrefix[] = "tls|commit|";
  if (command.rfind(kTlsCommitPrefix, 0) == 0) {
    const std::string fingerprint =
        command.substr(sizeof(kTlsCommitPrefix) - 1);
    if (device_transfer::validTlsCertificateSha256(fingerprint)) {
      queueTlsRotationControl(ble_transfer::Action::CommitTlsIdentity,
                              fingerprint);
      Serial.println("BLE Device Transfer: TLS rotation commit queued");
    } else {
      deviceTransferHttp.setLastError(
          "tls_rotation_fingerprint",
          "TLS rotation commit requires a lowercase SHA-256 fingerprint");
      queueTransferControl(ble_transfer::Action::None,
                           ble_transfer::NotifyGeneric);
    }
    return;
  }

  if (command == "tls|cancel") {
    queueTlsRotationControl(ble_transfer::Action::CancelTlsIdentity);
    Serial.println("BLE Device Transfer: TLS rotation cancel queued");
    return;
  }

  if (command == "enter|map") {
    // Maintenance boots service DSTS but have no map storage worker.
    // Never arm the entry latch that holds replies for that worker.
    if (firmware_maintenance::active()) {
      deviceTransferHttp.setLastError(
          "firmware_maintenance_active",
          "leave firmware maintenance before entering map transfer");
      queueTransferControl(ble_transfer::Action::None,
                           ble_transfer::NotifyGeneric);
      return;
    }
    queueTransferControl(ble_transfer::Action::EnableMap,
                         ble_transfer::NotifyMap |
                             ble_transfer::NotifyGeneric);
    Serial.println("BLE Device Transfer: map enter queued");
    return;
  }

  if (command == "enter|firmware") {
    if (kFirmwareMaintenanceSupported && !firmware_maintenance::active()) {
      deviceTransferHttp.setLastError(
          "firmware_maintenance_required",
          "prepare and reboot into firmware maintenance before OTA");
      queueTransferControl(ble_transfer::Action::None,
                           ble_transfer::NotifyGeneric);
    } else {
      queueTransferControl(ble_transfer::Action::EnableFirmware,
                           ble_transfer::NotifyGeneric);
      Serial.println("BLE Device Transfer: firmware enter queued");
    }
    return;
  }

  if (command == "prepare|firmware") {
    queueTransferControl(
        ble_transfer::Action::PrepareFirmwareMaintenance,
        ble_transfer::NotifyGeneric);
    Serial.println("BLE Device Transfer: firmware maintenance prepare queued");
    return;
  }

  if (command == "enter|debug") {
#if DEVICE_REMOTE_DEBUG
    if (deviceDebugHttp.initialized()) {
      deviceTransferHttp.clearPreferredNetwork();
      queueTransferControl(ble_transfer::Action::EnableDebug,
                           ble_transfer::NotifyGeneric);
      Serial.println("BLE Device Transfer: debug enter queued");
    } else {
      deviceTransferHttp.setLastError(
          "remote_debug_unavailable",
          "remote debug service did not initialize on this device");
      queueTransferControl(ble_transfer::Action::None,
                           ble_transfer::NotifyGeneric);
    }
#else
    deviceTransferHttp.setLastError(
        "remote_debug_unsupported",
        "this firmware has no remote debug capability");
    queueTransferControl(ble_transfer::Action::None,
                         ble_transfer::NotifyGeneric);
#endif
    return;
  }

  if (command == "enter|diagnostics") {
#if PERSISTENT_RIDE_DIAGNOSTICS
    if (bleSessionSupportsRideDiagnostics.load(std::memory_order_acquire)) {
      deviceTransferHttp.clearPreferredNetwork();
      queueTransferControl(ble_transfer::Action::EnableDiagnostics,
                           ble_transfer::NotifyGeneric);
      Serial.println("BLE Device Transfer: diagnostics enter queued");
    } else {
      deviceTransferHttp.setLastError(
          "ride_diagnostics_unsupported",
          "diagnostics capability was not negotiated");
      queueTransferControl(ble_transfer::Action::None,
                           ble_transfer::NotifyGeneric);
    }
#else
    deviceTransferHttp.setLastError(
        "ride_diagnostics_unsupported",
        "this firmware has no persistent ride diagnostics");
    queueTransferControl(ble_transfer::Action::None,
                         ble_transfer::NotifyGeneric);
#endif
    return;
  }

  if (command.rfind("live|2|", 0) == 0) {
    const std::string cursor = command.substr(7);
    const std::size_t separator = cursor.find('|');
    uint32_t boot = 0, after = 0;
    auto parseCursor = [](const std::string &text, uint32_t &out) {
      if (text.empty() || text.size() > 10) return false;
      uint64_t number = 0;
      for (char c : text) {
        if (c < '0' || c > '9') return false;
        number = number * 10 + static_cast<unsigned>(c - '0');
        if (number > UINT32_MAX) return false;
      }
      out = static_cast<uint32_t>(number); return true;
    };
    const uint32_t now = millis();
    if (bleSessionSupportsRideDiagnostics.load(std::memory_order_acquire) &&
        separator != std::string::npos &&
        parseCursor(cursor.substr(0, separator), boot) &&
        parseCursor(cursor.substr(separator + 1), after) &&
        static_cast<uint32_t>(now - diagnosticsLiveLastRequest.load()) >= 1000U) {
      diagnosticsLiveLastRequest.store(now);
      diagnosticsLiveBoot.store(boot); diagnosticsLiveAfter.store(after);
      diagnosticsLiveRequested.store(true);
      queueTransferControl(ble_transfer::Action::None, ble_transfer::NotifyGeneric);
    }
    return;
  }

  if (command.rfind("policy|", 0) == 0) {
    ride_diagnostics::policy_v2::Request policy;
    if (!bleSessionSupportsRideDiagnostics.load(std::memory_order_acquire) ||
        !ride_diagnostics::policy_v2::parse(command, policy) ||
        !ride_diagnostics::applyCapturePolicy(policy)) {
      deviceTransferHttp.setLastError("diagnostics_policy_rejected",
          "policy registry, capture, generation or resource limits did not match");
    }
    queueTransferControl(ble_transfer::Action::None, ble_transfer::NotifyGeneric);
    return;
  }

  if (command.rfind("capture|", 0) == 0) {
    ride_diagnostics::control::CaptureBinding binding;
    if (!bleSessionSupportsRideDiagnostics.load(std::memory_order_acquire) ||
        !ride_diagnostics::control::parseCaptureBinding(command, binding) ||
        !ride_diagnostics::bindCapture(
            binding.captureId.c_str(),
            binding.mode ==
                ride_diagnostics::control::CaptureMode::Detailed)) {
      deviceTransferHttp.setLastError("capture_rejected",
                                      "capture binding was malformed or unsupported");
    }
    queueTransferControl(ble_transfer::Action::None,
                         ble_transfer::NotifyGeneric);
    return;
  }

  if (command.rfind("mark|", 0) == 0) {
    ride_diagnostics::control::IssueMarker marker;
    if (!bleSessionSupportsRideDiagnostics.load(std::memory_order_acquire) ||
        !ride_diagnostics::control::parseIssueMarker(command, marker) ||
        !ride_diagnostics::markIssue(marker.code.c_str(), marker.sequence,
            marker.incidentId.empty() ? nullptr : marker.incidentId.c_str())) {
      deviceTransferHttp.setLastError("marker_rejected",
                                      "issue marker was malformed or unsupported");
    }
    queueTransferControl(ble_transfer::Action::None,
                         ble_transfer::NotifyGeneric);
    return;
  }

  if (command == "capture_end") {
    if (bleSessionSupportsRideDiagnostics.load(std::memory_order_acquire))
      ride_diagnostics::clearCapture();
    queueTransferControl(ble_transfer::Action::None,
                         ble_transfer::NotifyGeneric);
    return;
  }

  if (command == "enter|debug|h1|e") {
#if DEVICE_REMOTE_DEBUG
    if (deviceDebugHttp.initialized() &&
        deviceTransferHttp.forceHotspotFallbackAfterEndpointFailure()) {
      queueTransferControl(ble_transfer::Action::EnableDebug,
                           ble_transfer::NotifyGeneric);
      Serial.println(
          "BLE Device Transfer: endpoint-fallback debug enter queued");
    } else {
      deviceTransferHttp.setLastError(
          "remote_debug_unavailable",
          "endpoint-fallback debug session could not be prepared");
      queueTransferControl(ble_transfer::Action::None,
                           ble_transfer::NotifyGeneric);
    }
#else
    deviceTransferHttp.setLastError(
        "remote_debug_unsupported",
        "this firmware has no remote debug capability");
    queueTransferControl(ble_transfer::Action::None,
                         ble_transfer::NotifyGeneric);
#endif
    return;
  }

  if (command == "enter|diagnostics|h1|e") {
#if PERSISTENT_RIDE_DIAGNOSTICS
    if (bleSessionSupportsRideDiagnostics.load(std::memory_order_acquire) &&
        deviceTransferHttp.forceHotspotFallbackAfterEndpointFailure()) {
      queueTransferControl(ble_transfer::Action::EnableDiagnostics,
                           ble_transfer::NotifyGeneric);
      Serial.println(
          "BLE Device Transfer: endpoint-fallback diagnostics enter queued");
    } else {
      deviceTransferHttp.setLastError(
          "ride_diagnostics_unavailable",
          "endpoint-fallback diagnostics session could not be prepared");
      queueTransferControl(ble_transfer::Action::None,
                           ble_transfer::NotifyGeneric);
    }
#else
    deviceTransferHttp.setLastError(
        "ride_diagnostics_unsupported",
        "this firmware has no persistent ride diagnostics");
    queueTransferControl(ble_transfer::Action::None,
                         ble_transfer::NotifyGeneric);
#endif
    return;
  }

  if (command == "exit") {
    queueTransferControl(ble_transfer::Action::DisableAll,
                         ble_transfer::NotifyMap |
                             ble_transfer::NotifyGeneric);
    Serial.println("BLE Device Transfer: exit queued");
    return;
  }

  Serial.printf("BLE Device Transfer: rejected unknown command '%s'\n",
                command.c_str());
  queueTransferControl(ble_transfer::Action::None,
                       ble_transfer::NotifyGeneric);
}

static void handleRouteGeometryPayload(const uint8_t *data, size_t len,
                                       const char *source) {
  power_metrics::noteBlePacket(power_metrics::BlePacketClass::Route);
  if (len == 0) {
    lastRouteHash = 0;
    lastRouteLen = 0;
    Serial.printf("BLE: %s route geometry cleared\n",
                  source == nullptr ? "unknown" : source);
    bleDebugStats.updateWith([](BLEDebugStats &stats) {
      ++stats.routePacketCount;
      stats.lastRoutePacketMs = millis();
      stats.currentRoute = false;
    });
    routeOverlay.clear();
    // Navigation stopped: the saved route under a detour goes too.
    if constexpr (RouteReferenceTrack::ENABLED)
      routeReferenceTrack.clear();
    clearCurrentNavigationData();
    requestMapRender(map_render_policy::Reason::Route);
    return;
  }

  if (data == nullptr) {
    Serial.printf("BLE: Rejected %s route geometry: null payload\n",
                  source == nullptr ? "unknown" : source);
    return;
  }

  uint32_t hash = 0;
  for (size_t i = 0; i < len; i++) {
    hash = hash * 31 + data[i];
  }

  const bool hadRoute = routeOverlay.hasRoute();
  // The checksum is only a fast prefilter: different valid packets can share
  // it, and a collision must not bypass route validation or replace GPS alone.
  const bool routeUnchanged = hash == lastRouteHash && len == lastRouteLen &&
                              routeOverlay.matchesRouteData(data, len);
  if (!routeUnchanged) {
    if (!routeOverlay.parseRouteData(data, len))
      return; // Rejected input must not change map position or screen entry.
  }
  // A repeated valid route can be the first route of a new session.
  bleDebugStats.updateWith([](BLEDebugStats &stats) {
    stats.currentRoute = true;
  });

  if (len >= 8) {
    const bool seedMapStart = !gpsReceivedFromApp;
    int32_t routeStartLat = 0;
    int32_t routeStartLon = 0;
    if (seedMapStart) {
      memcpy(&routeStartLat, data, sizeof(routeStartLat));
      memcpy(&routeStartLon, data + sizeof(routeStartLon),
             sizeof(routeStartLon));
      gps.gpsData.latitude = (double)routeStartLat / 1000000.0;
      gps.gpsData.longitude = (double)routeStartLon / 1000000.0;
    }
    if (noteNavigationInputForMapEntry()) {
      Serial.println(seedMapStart
                         ? "BLE route geometry: seeded map start; "
                           "transitioning to map"
                         : "BLE route geometry: fresh post-pairing route; "
                           "transitioning to map");
    }
  }

  if (routeUnchanged) {
    return;
  }

  Serial.printf("BLE: %s route geometry received: %u bytes\n",
                source == nullptr ? "unknown" : source, (unsigned)len);
  bleDebugStats.updateWith([](BLEDebugStats &stats) {
    ++stats.routePacketCount;
    stats.lastRoutePacketMs = millis();
  });

  lastRouteHash = hash;
  lastRouteLen = len;
  // Route geometry is a live foreground input, not part of the expensive base
  // frame. Only a transition into or out of usable route geometry forces a
  // base request; ordinary sliding-window replacement is picked up on the next
  // UI tick and must not cancel a long 3D render. A valid single-point route
  // also retires the previous usable route's course-up semantics.
  if (hadRoute != routeOverlay.hasRoute())
    requestMapRender(map_render_policy::Reason::Route);
}

static void handleGpsPayload(
    const uint8_t *data, size_t len, const char *source,
    const gps_input_freshness::ArrivalBatch &arrivals,
    uint32_t payloadGeneration, const Recipient &sender) {
  gps_position_protocol::Packet packet{};
  // While the board's own receiver holds a valid fix, the phone's position
  // still feeds ride automation and diagnostics but not the shared position
  // record (position_source decides; every board without a receiver accepts).
  // Only the ride writer may update totals, including clearing them.
  const bool appliesToPosition =
      position_source::acceptsPhonePosition(millis());
  if (!gps_position_protocol::decode(data, len, packet)) {
    Serial.printf("BLE: Rejected malformed %s GPS position (%u bytes)\n",
                  source == nullptr ? "unknown" : source,
                  static_cast<unsigned>(len));
    return;
  }
  if (!BICINO_EXPLICIT_LEASE || writerLink().owns(sender)) {
    gps_position_protocol::apply(packet, appliesToPosition, gps.gpsData);
    phoneRideTotalsStamp =
        phone_ride_totals::received(millis(), payloadGeneration);
  } else if (appliesToPosition) {
    // An idle map update must neither clear nor refresh ride totals.
    gps_position_protocol::applyPosition(packet, gps.gpsData);
  }

  bool rtcTimestampSynced = false;
  if (packet.hasUnixTime) {
    const uint32_t now = millis();
    const waveshare_board::rtc::Status &rtcStatus =
        waveshare_board::rtc::status();
    if (!rtcStatus.timeValid || lastBleRtcSyncMs == 0 ||
        now - lastBleRtcSyncMs >= BLE_RTC_SYNC_INTERVAL_MS) {
      rtcTimestampSynced = waveshare_board::rtc::syncFromUnixTime(
          static_cast<time_t>(packet.unixTime), "BLE GPS timestamp");
      if (rtcTimestampSynced) {
        lastBleRtcSyncMs = now;
        (void)ride_diagnostics::recordClockAnchor();
      }
    }
  }

  gpsFreshnessState.accept(arrivals);
  const auto sourceSample = gps_input_freshness::sourceSampleFrom(packet, arrivals.lastPacketMs);
  if (appliesToPosition) {
    position_source::notePhonePosition(millis());
    gps.presentationSample = sourceSample;
  }
  bleDebugStats.update([&](BLEDebugStats &stats) {
    stats.gpsSource = sourceSample;
    stats.gpsPacketCount = gpsFreshnessState.packetCount;
    stats.lastGpsPacketMs = gpsFreshnessState.lastPacketMs;
    stats.lastGpsPacketGapMs = gpsFreshnessState.lastGapMs;
    stats.maximumGpsPacketGapMs = gpsFreshnessState.maximumGapMs;
#ifdef WAVESHARE_EPAPER_397
    stats.lastGpsCaptureAgeMs = packet.hasSampleAge ? packet.sampleAgeMs : 0U;
    stats.lastGpsCapturedAtMs = sourceSample.capturedAtMs;
#endif
  });

  const uint32_t nowMs = millis();
  const uint32_t previousDiagnosticGpsLogMs =
      lastRideDiagnosticsGpsLogMs.load(std::memory_order_acquire);
  if (previousDiagnosticGpsLogMs == 0 ||
      static_cast<uint32_t>(nowMs - previousDiagnosticGpsLogMs) >= 30'000U) {
    lastRideDiagnosticsGpsLogMs.store(nowMs, std::memory_order_release);
    char fields[320] = {};
    snprintf(fields, sizeof(fields),
             "{\"fixValid\":%s,\"speedAvailable\":%s,"
             "\"accuracyAvailable\":%s,\"lastGapMs\":%lu,"
             "\"maximumGapMs\":%lu,\"sourceAgeKnown\":%s,"
             "\"sourceAgeMs\":%lu,\"mailboxDelayMs\":%lu}",
             packet.fixValid ? "true" : "false",
             packet.hasSpeed ? "true" : "false",
             packet.hasHorizontalAccuracy ? "true" : "false",
             static_cast<unsigned long>(bleDebugStats.read().lastGpsPacketGapMs),
             static_cast<unsigned long>(bleDebugStats.read().maximumGpsPacketGapMs),
             sourceSample.ageKnown ? "true" : "false",
             static_cast<unsigned long>(sourceSample.ageKnown ? nowMs - sourceSample.capturedAtMs : 0),
             static_cast<unsigned long>(nowMs - arrivals.lastPacketMs));
    ride_diagnostics::record(ride_diagnostics::Level::Info, "gps",
                             "quality_checkpoint", fields);
  }

  if (packet.hasRideDetectionQuality && arrivals.packetCount > 0) {
    GpsRideObservation observation{};
    observation.source = RidePositionSource::AuthenticatedBle;
    observation.fixAvailable = true;
    observation.fixValid = packet.fixValid;
    observation.speedAvailable = packet.hasSpeed;
    observation.speedMetersPerSecond =
        static_cast<float>(packet.speedCentimetersPerSecond) / 100.0F;
    observation.locationAvailable = true;
    observation.latitude =
        static_cast<double>(packet.latitudeMicrodegrees) / 1'000'000.0;
    observation.longitude =
        static_cast<double>(packet.longitudeMicrodegrees) / 1'000'000.0;
    observation.horizontalUncertaintyAvailable =
        packet.hasHorizontalAccuracy;
    observation.horizontalUncertaintyMeters =
        static_cast<float>(packet.horizontalAccuracyDecimeters) / 10.0F;
    observation.capturedAtMs = gps_position_protocol::capturedAtMs(
        arrivals.lastPacketMs,
        packet.hasSampleAge ? packet.sampleAgeMs : 0U);
    publishAuthenticatedBleGpsRideObservation(observation);
  }

#if FIRMWARE_DIAGNOSTICS
  Serial.printf("BLE: %s GPS position received: heading=%u rtcSync=%d "
                "gapMs=%lu maxGapMs=%lu\n",
                source == nullptr ? "unknown" : source,
                (unsigned)gps.gpsData.heading,
                rtcTimestampSynced,
                (unsigned long)bleDebugStats.read().lastGpsPacketGapMs,
                (unsigned long)bleDebugStats.read().maximumGpsPacketGapMs
  );
#endif

  if (noteNavigationInputForMapEntry()) {
    Serial.println("BLE GPS: Fresh position received, transitioning to map...");
  }

  // Retain every accepted fix. The LVGL owner updates lightweight telemetry and
  // the position marker immediately, then independently decides whether the
  // vector-map background crossed its time/movement/heading thresholds.
}

static workout_telemetry::ApplyResult
handleWorkoutTelemetryPayload(const uint8_t *data, size_t len,
                              const char *source) {
  power_metrics::noteBlePacket(power_metrics::BlePacketClass::Workout);
  if (!requireAuthenticated("workout telemetry")) {
    return workout_telemetry::ApplyResult::RejectedUnauthenticated;
  }
  if (data && len && data[0] == workout_zone_wire::FRAME_KIND &&
      (!workout_zones::ENABLED || !(writerLink().clientVersion >= ride_ble_protocol_generated::WORKOUT_ZONES_V1_MINIMUM_CLIENT_VERSION))) {
    return workout_telemetry::ApplyResult::RejectedKind;
  }
  const workout_telemetry::ApplyResult result =
      workout_telemetry_runtime::ingestFrame(data, len, millis(), true);
  static int lastDiagnosticWorkoutResult = -1;
  static uint32_t lastDiagnosticWorkoutRecordMs = 0;
  const uint32_t nowMs = millis();
  const int resultValue = static_cast<int>(result);
  if (resultValue != lastDiagnosticWorkoutResult ||
      static_cast<uint32_t>(nowMs - lastDiagnosticWorkoutRecordMs) >=
          30'000U) {
    lastDiagnosticWorkoutResult = resultValue;
    lastDiagnosticWorkoutRecordMs = nowMs;
    char diagnosticFields[128] = {};
    snprintf(diagnosticFields, sizeof(diagnosticFields),
             "{\"result\":\"%s\"}",
             workout_telemetry::applyResultName(result));
    (void)ride_diagnostics::record(
        result == workout_telemetry::ApplyResult::Applied ||
                result == workout_telemetry::ApplyResult::Cleared
            ? ride_diagnostics::Level::Info
            : ride_diagnostics::Level::Warning,
        "workout", "telemetry_boundary", diagnosticFields);
  }
  switch (result) {
  case workout_telemetry::ApplyResult::Applied:
  case workout_telemetry::ApplyResult::Cleared: {
    const bool active = workout_telemetry_runtime::isCurrentWorkoutActive();
    bleDebugStats.update([active](BLEDebugStats &stats) {
      stats.currentWorkout = active;
    });
    // Health metrics remain RAM-only and are intentionally absent from logs.
    ui_scheduler::notify(ui_scheduler::WakeReason::Ble);
    return result;
  }
  default:
    Serial.printf("BLE Workout: rejected %s frame (%s)\n",
                  source == nullptr ? "unknown" : source,
                  workout_telemetry::applyResultName(result));
    return result;
  }
}

static void handleMapSetting(uint8_t settingId, int32_t settingValue,
                             const char *source) {
  if (board_traits::epaper && (settingId == 4 || settingId == 6 ||
      settingId == 11 || settingId == 12 || settingId == 15 ||
      settingId == 25 || settingId == 26 || settingId == 35 ||
      settingId == 36 || settingId == 37)) return;
  bleDebugStats.updateWith([](BLEDebugStats &stats) {
    ++stats.settingsPacketCount;
    stats.lastSettingsPacketMs = millis();
  });
  if (settingId == map_profile_protocol::MAP_NAVIGATION_ROTATION_SETTING_ID &&
      (!map_profile_protocol::STABLE_CAMERA_ENABLED ||
       !bleSessionSupportsMapNavigationOrientation))
    return;
  if (map_profile_protocol::isLabelSetting(settingId) &&
      !bleSessionSupportsStreetLabels) {
    Serial.printf("BLE Settings: ignored unnegotiated label setting %u\n",
                  settingId);
    return;
  }
  if (settingId == map_profile_protocol::MAP_NAVIGATION_3D_BUILDINGS_SETTING_ID &&
      !bleSessionSupports3DBuildings) {
    Serial.println("BLE Settings: ignored unnegotiated 3D buildings setting");
    return;
  }
  if (map_profile_protocol::isIndependentSetting(settingId)) {
    bleSessionUsesIndependentMapProfiles = true;
  }
  const bool mirrorLegacyMapProfile =
      map_profile_protocol::shouldMirrorLegacySetting(
          settingId, bleSessionUsesIndependentMapProfiles);
  const auto persistMapProfileSetting = [&]() {
    settingsPrefs.begin("mapSettings", false);
    map_profile_persistence::persistSetting(
        settingsPrefs, mapRenderSettings.mapStyle,
        mapRenderSettings.mapNavigationStyle,
        mapRenderSettings.navigationOverlayVisibilityMask, settingId,
        mirrorLegacyMapProfile);
    settingsPrefs.end();
  };

  switch (settingId) {
  case 1:
    mapRenderSettings.mapStyle.minPolygonSize =
        (uint8_t)map_profile_protocol::clampValue(settingId, settingValue);
    if (mirrorLegacyMapProfile) {
      mapRenderSettings.mapNavigationStyle.minPolygonSize =
          mapRenderSettings.mapStyle.minPolygonSize;
    }
    persistMapProfileSetting();
    Serial.printf("BLE Settings: minPolygonSize = %d (saved)\n",
                  mapRenderSettings.mapStyle.minPolygonSize);
    break;
  case 2:
    mapRenderSettings.mapStyle.detailLevel =
        (uint8_t)map_profile_protocol::clampValue(settingId, settingValue);
    if (mirrorLegacyMapProfile) {
      mapRenderSettings.mapNavigationStyle.detailLevel =
          mapRenderSettings.mapStyle.detailLevel;
    }
    persistMapProfileSetting();
    Serial.printf("BLE Settings: detailLevel = %d (saved)\n",
                  mapRenderSettings.mapStyle.detailLevel);
    break;
  case 3:
    mapRenderSettings.mapStyle.routeLineWidth =
        (uint8_t)map_profile_protocol::clampValue(settingId, settingValue);
    if (mirrorLegacyMapProfile) {
      mapRenderSettings.mapNavigationStyle.routeLineWidth =
          mapRenderSettings.mapStyle.routeLineWidth;
    }
    persistMapProfileSetting();
    Serial.printf("BLE Settings: routeLineWidth = %d (saved)\n",
                  mapRenderSettings.mapStyle.routeLineWidth);
    break;
  case 9:
    mapRenderSettings.mapStyle.streetLineWidth = static_cast<uint8_t>(
        map_profile_protocol::absoluteStreetWidthFromLegacyBoost(
            map_profile_protocol::clampValue(settingId, settingValue)));
    if (mirrorLegacyMapProfile) {
      mapRenderSettings.mapNavigationStyle.streetLineWidth =
          mapRenderSettings.mapStyle.streetLineWidth;
    }
    persistMapProfileSetting();
    Serial.printf("BLE Settings: streetLineWidth = %d px (saved)\n",
                  mapRenderSettings.mapStyle.streetLineWidth);
    break;
  case 10:
    mapRenderSettings.mapStyle.positionMarkerScale =
        (uint8_t)map_profile_protocol::clampValue(settingId, settingValue);
    if (mirrorLegacyMapProfile) {
      mapRenderSettings.mapNavigationStyle.positionMarkerScale =
          mapRenderSettings.mapStyle.positionMarkerScale;
    }
    persistMapProfileSetting();
    Serial.printf("BLE Settings: positionMarkerScale = %d (saved)\n",
                  mapRenderSettings.mapStyle.positionMarkerScale);
    break;
  case 11:
    mapRenderSettings.tapToSwitchScreens = settingValue != 0 ? 1 : 0;
    settingsPrefs.begin("mapSettings", false);
    settingsPrefs.putUChar("tapSwitch", mapRenderSettings.tapToSwitchScreens);
    settingsPrefs.end();
    Serial.printf("BLE Settings: tapToSwitchScreens = %d (saved)\n",
                  mapRenderSettings.tapToSwitchScreens);
    break;
  case social_riders::MARKER_SCALE_SETTING_ID: {
    // The phone re-sends this after every capability negotiation; only a
    // change reaches flash. The overlay picks it up on its next tick.
    const uint16_t scale = social_riders::clampMarkerScale(settingValue);
    if (scale != mapRenderSettings.friendMarkerScalePercent) {
      mapRenderSettings.friendMarkerScalePercent = scale;
      settingsPrefs.begin("mapSettings", false);
      settingsPrefs.putUShort("friendScale", scale);
      settingsPrefs.end();
    }
    Serial.printf("BLE Settings: friendMarkerScale = %u%%\n", unsigned(scale));
    break;
  }
  case device_language_setting::SETTING_ID: {
    // Unknown values and languages this image lacks are English. The phone
    // re-sends it on every connection; only a change reaches flash.
    if (device_language_setting::applyAndStore(settingValue)) {
      // A stored destination status is a text key, drawn again in the new
      // language. Screens built with their titles pick the language up when
      // they are next built.
      portENTER_CRITICAL(&destinationPickerMux);
      destinationPickerStatus.revision++;
      portEXIT_CRITICAL(&destinationPickerMux);
      ui_scheduler::notify(ui_scheduler::WakeReason::Ble);
    }
    Serial.printf("BLE Settings: language = %ld (active %u)\n",
                  static_cast<long>(settingValue),
                  static_cast<unsigned>(i18n::activeLanguageId()));
    return;
  }
  case local_time::SETTING_ID: {
    // Firmware without the Clock screen has no use for it and stores nothing.
    if constexpr (!screen_configuration_protocol::CLOCK_FACE_ENABLED)
      return;
    // The phone re-sends this on every connection and when its zone or clock
    // style changes; only a change reaches flash. The RTC itself stays UTC.
    if (!local_time::isValidSetting(settingValue)) {
      Serial.printf("BLE Settings: rejected local time 0x%08lx from %s\n",
                    static_cast<unsigned long>(settingValue),
                    source == nullptr ? "unknown" : source);
      return;
    }
    if (localTimeSetting.exchange(settingValue) != settingValue) {
      settingsPrefs.begin("mapSettings", false);
      settingsPrefs.putInt("localTime", settingValue);
      settingsPrefs.end();
    }
    const local_time::Zone zone = local_time::decodeSetting(settingValue);
    Serial.printf("BLE Settings: localTime = UTC%+d min, %s-hour\n",
                  static_cast<int>(zone.utcOffsetMinutes),
                  zone.twelveHour ? "12" : "24");
    return;
  }
  case 12:
    if (!displayPowerManager.requestUserBrightness(settingValue)) {
      Serial.printf("BLE Settings: brightness persistence failed from %s\n",
                    source == nullptr ? "unknown" : source);
      return;
    }
#ifdef DISPLAY_POWER_DIAGNOSTICS
    Serial.printf("BLE Settings: brightness = %u%% (saved, pending)\n",
                  displayPowerManager.savedBrightnessPercent());
#endif
    return;
  case display_power::kAutomaticDisplayOffSettingID:
    if (!display_power::isBooleanSettingValue(settingValue)) {
      Serial.printf("BLE Settings: rejected automatic display-off value %ld from %s\n",
                    (long)settingValue,
                    source == nullptr ? "unknown" : source);
      return;
    }
    if (!display_power::applyAutomaticDisplayOffSetting(displayPowerManager,
                                                        settingValue)) {
      Serial.printf("BLE Settings: automatic display-off persistence failed from %s\n",
                    source == nullptr ? "unknown" : source);
      return;
    }
    Serial.printf("BLE Settings: automaticDisplayOff = %s (saved)\n",
                  settingValue == 1 ? "on" : "off");
    return;
  case display_power::kDisplayInactivityTimeoutsSettingID: {
    display_power::InactivityTimeouts timeouts;
    if (!display_power::decodeInactivityTimeouts(settingValue, timeouts)) {
      Serial.printf(
          "BLE Settings: rejected display inactivity timeouts value %ld from %s\n",
          (long)settingValue, source == nullptr ? "unknown" : source);
      return;
    }
    if (!displayPowerManager.requestDisplayInactivityTimeouts(
            timeouts.dimAfterSeconds, timeouts.displayOffAfterSeconds)) {
      Serial.printf(
          "BLE Settings: display inactivity timeout persistence failed from %s\n",
          source == nullptr ? "unknown" : source);
      return;
    }
    Serial.printf(
        "BLE Settings: display inactivity timeouts dim=%us off=%us (saved)\n",
        static_cast<unsigned>(timeouts.dimAfterSeconds),
        static_cast<unsigned>(timeouts.displayOffAfterSeconds));
    return;
  }
  case 13: {
    settingValue = device_screen_protocol::applyCompatibility(
        settingValue, mapRenderSettings.enabledScreensMask);
    mapRenderSettings.enabledScreensMask =
        normalizedEnabledScreensMask(settingValue);
    mapRenderSettings.defaultScreen = normalizedDefaultScreen(
        mapRenderSettings.defaultScreen, mapRenderSettings.enabledScreensMask);
    settingsPrefs.begin("mapSettings", false);
    settingsPrefs.putUChar("screenMask", mapRenderSettings.enabledScreensMask);
    settingsPrefs.putUChar("defaultScreen", mapRenderSettings.defaultScreen);
    settingsPrefs.end();
    applyDeviceScreenSettings();
    Serial.printf("BLE Settings: enabledScreensMask = 0x%02X (saved)\n",
                  mapRenderSettings.enabledScreensMask);
    break;
  }
  case 14:
    mapRenderSettings.defaultScreen = normalizedDefaultScreen(
        settingValue, mapRenderSettings.enabledScreensMask);
    settingsPrefs.begin("mapSettings", false);
    settingsPrefs.putUChar("defaultScreen", mapRenderSettings.defaultScreen);
    settingsPrefs.end();
    Serial.printf("BLE Settings: defaultScreen = %d (saved)\n",
                  mapRenderSettings.defaultScreen);
    break;
  case 15: {
    using namespace disconnected_timeout_setting;
    const auto result = apply(settingsPrefs, settingValue,
                              mapRenderSettings.disconnectedSleepTimeoutSeconds);
    if (result != Result::Applied) {
      Serial.printf("BLE Settings: disconnected sleep timeout %s\n",
                    result == Result::Invalid ? "invalid" : "persistence failed");
      return;
    }
    Serial.printf("BLE Settings: disconnectedSleepTimeoutSeconds = %lu "
                  "(saved, 0=never)\n",
                  (unsigned long)mapRenderSettings.disconnectedSleepTimeoutSeconds);
    break;
  }
  case 4:
    Serial.println("BLE Settings: ignoring legacy displayRotation; rotation "
                   "is selected by the firmware target");
    break;
  case 5:
    Serial.println("BLE Settings: Reboot command received! Restarting...");
    delay(500);
    power.deviceRestart();
    return;
  case 6:
    mapRenderSettings.mapRotationMode =
        (uint8_t)std::min(std::max(settingValue, (int32_t)0), (int32_t)1);
    settingsPrefs.begin("mapSettings", false);
    settingsPrefs.putUChar("mapRotMode", mapRenderSettings.mapRotationMode);
    settingsPrefs.end();
    Serial.printf("BLE Settings: mapRotationMode = %d (saved)\n",
                  mapRenderSettings.mapRotationMode);
    break;
  case 7: {
    extern uint8_t zoom;
    mapRenderSettings.mapStyle.zoomLevel =
        (uint8_t)map_profile_protocol::clampValue(settingId, settingValue);
    if (mirrorLegacyMapProfile) {
      mapRenderSettings.mapNavigationStyle.zoomLevel =
          mapRenderSettings.mapStyle.zoomLevel;
    }
    if (isMapScreenActive()) {
      zoom = mapRenderSettings.mapStyle.zoomLevel;
    } else if (map_profile_protocol::shouldApplyMirroredZoomToMapNavigation(
                   mirrorLegacyMapProfile, isMapGuidanceScreenActive())) {
      zoom = mapRenderSettings.mapNavigationStyle.zoomLevel;
    }
    persistMapProfileSetting();
    Serial.printf("BLE Settings: zoomLevel = %d (saved)\n",
                  mapRenderSettings.mapStyle.zoomLevel);
    break;
  }
  case 8: {
    const uint32_t mask = (uint32_t)settingValue;
    mapRenderSettings.mapStyle.visibilityMask =
        normalizedMapFeatureVisibilityMask(mask);
    if (mirrorLegacyMapProfile) {
      mapRenderSettings.mapNavigationStyle.visibilityMask =
          mapRenderSettings.mapStyle.visibilityMask & ~map_profile_protocol::TERRAIN_EXPERIMENT_MASK;
    }
    mapRenderSettings.navigationOverlayVisibilityMask =
        mask & MAP_VISIBILITY_OVERLAY_MASK;
    persistMapProfileSetting();
    Serial.printf("BLE Settings: visibilityMask = 0x%08X (saved)\n",
                  mask);
    break;
  }
  case 16:
    mapRenderSettings.mapNavigationStyle.minPolygonSize =
        (uint8_t)map_profile_protocol::clampValue(settingId, settingValue);
    persistMapProfileSetting();
    break;
  case 17:
    mapRenderSettings.mapNavigationStyle.detailLevel =
        (uint8_t)map_profile_protocol::clampValue(settingId, settingValue);
    persistMapProfileSetting();
    break;
  case 18:
    mapRenderSettings.mapNavigationStyle.routeLineWidth =
        (uint8_t)map_profile_protocol::clampValue(settingId, settingValue);
    persistMapProfileSetting();
    break;
  case 19:
    mapRenderSettings.mapNavigationStyle.zoomLevel =
        (uint8_t)map_profile_protocol::clampValue(settingId, settingValue);
    if (isMapGuidanceScreenActive()) {
      extern uint8_t zoom;
      zoom = mapRenderSettings.mapNavigationStyle.zoomLevel;
    }
    persistMapProfileSetting();
    break;
  case 20:
    mapRenderSettings.mapNavigationStyle.visibilityMask =
        normalizedMapFeatureVisibilityMask((uint32_t)settingValue) &
        ~map_profile_protocol::NON_NAVIGATION_TERRAIN;
    persistMapProfileSetting();
    break;
  case 21:
    mapRenderSettings.mapNavigationStyle.streetLineWidth =
        static_cast<uint8_t>(
            map_profile_protocol::absoluteStreetWidthFromLegacyBoost(
                map_profile_protocol::clampValue(settingId, settingValue)));
    persistMapProfileSetting();
    break;
  case 22:
    mapRenderSettings.mapNavigationStyle.positionMarkerScale =
        (uint8_t)map_profile_protocol::clampValue(settingId, settingValue);
    persistMapProfileSetting();
    break;
  case 23:
    if (settingValue < 0 || settingValue > 100) {
      Serial.printf("BLE Settings: rejected phone battery level %ld from %s\n",
                    (long)settingValue,
                    source == nullptr ? "unknown" : source);
      return;
    }
    phoneBatteryLevelPercent = static_cast<int16_t>(settingValue);
    Serial.printf("BLE Settings: phoneBatteryLevel = %d%%\n",
                  phoneBatteryLevelPercent.load());
    return;
  case 24:
    if (settingValue < 0 || settingValue > 1) {
      Serial.printf("BLE Settings: rejected phone charging state %ld from %s\n",
                    (long)settingValue,
                    source == nullptr ? "unknown" : source);
      return;
    }
    phoneBatteryCharging = settingValue == 1;
    Serial.printf("BLE Settings: phoneBatteryCharging = %s\n",
                  phoneBatteryCharging ? "yes" : "no");
    return;
  case map_profile_protocol::MAP_NAVIGATION_BIRDS_EYE_SETTING_ID:
    mapRenderSettings.mapNavigationBirdsEyeEnabled =
        map_profile_protocol::clampValue(settingId, settingValue) != 0;
    settingsPrefs.begin("mapSettings", false);
    map_profile_persistence::persistBirdsEyeEnabled(
        settingsPrefs, mapRenderSettings.mapNavigationBirdsEyeEnabled);
    settingsPrefs.end();
    Serial.printf("BLE Settings: mapNavigationBirdsEye = %s (saved)\n",
                  mapRenderSettings.mapNavigationBirdsEyeEnabled ? "on"
                                                                  : "off");
    break;
  case map_profile_protocol::MAP_NAVIGATION_BIRDS_EYE_PERSPECTIVE_SETTING_ID:
    mapRenderSettings.mapNavigationBirdsEyePerspective =
        static_cast<uint8_t>(
            map_profile_protocol::clampValue(settingId, settingValue));
    settingsPrefs.begin("mapSettings", false);
    map_profile_persistence::persistBirdsEyePerspective(
        settingsPrefs, mapRenderSettings.mapNavigationBirdsEyePerspective);
    settingsPrefs.end();
    Serial.printf("BLE Settings: mapNavigationBirdsEyePerspective = %u "
                  "(saved)\n",
                  mapRenderSettings.mapNavigationBirdsEyePerspective);
    break;
  case map_profile_protocol::MAP_LABEL_DENSITY_SETTING_ID:
    mapRenderSettings.mapStyle.labelDensity = static_cast<uint8_t>(
        map_profile_protocol::clampValue(settingId, settingValue));
    persistMapProfileSetting();
    break;
  case map_profile_protocol::MAP_LABEL_LANGUAGE_MODE_SETTING_ID:
    mapRenderSettings.mapStyle.labelLanguageMode = static_cast<uint8_t>(
        map_profile_protocol::clampValue(settingId, settingValue));
    persistMapProfileSetting();
    break;
  case map_profile_protocol::MAP_LABEL_TEXT_SIZE_SETTING_ID:
    mapRenderSettings.mapStyle.labelTextSize = static_cast<uint8_t>(
        map_profile_protocol::clampValue(settingId, settingValue));
    persistMapProfileSetting();
    break;
  case map_profile_protocol::MAP_LABEL_ORIENTATION_SETTING_ID:
    mapRenderSettings.mapStyle.labelOrientation = static_cast<uint8_t>(
        map_profile_protocol::clampValue(settingId, settingValue));
    persistMapProfileSetting();
    break;
  case map_profile_protocol::MAP_NAVIGATION_LABEL_DENSITY_SETTING_ID:
    mapRenderSettings.mapNavigationStyle.labelDensity = static_cast<uint8_t>(
        map_profile_protocol::clampValue(settingId, settingValue));
    persistMapProfileSetting();
    break;
  case map_profile_protocol::MAP_NAVIGATION_LABEL_LANGUAGE_MODE_SETTING_ID:
    mapRenderSettings.mapNavigationStyle.labelLanguageMode =
        static_cast<uint8_t>(
            map_profile_protocol::clampValue(settingId, settingValue));
    persistMapProfileSetting();
    break;
  case map_profile_protocol::MAP_NAVIGATION_LABEL_TEXT_SIZE_SETTING_ID:
    mapRenderSettings.mapNavigationStyle.labelTextSize = static_cast<uint8_t>(
        map_profile_protocol::clampValue(settingId, settingValue));
    persistMapProfileSetting();
    break;
  case map_profile_protocol::MAP_NAVIGATION_LABEL_ORIENTATION_SETTING_ID:
    mapRenderSettings.mapNavigationStyle.labelOrientation =
        static_cast<uint8_t>(
            map_profile_protocol::clampValue(settingId, settingValue));
    persistMapProfileSetting();
    break;
  case map_profile_protocol::MAP_NAVIGATION_3D_BUILDINGS_SETTING_ID:
    mapRenderSettings.mapNavigation3DBuildingsEnabled =
        map_profile_protocol::clampValue(settingId, settingValue) != 0;
    settingsPrefs.begin("mapSettings", false);
    map_profile_persistence::persist3DBuildingsEnabled(
        settingsPrefs, mapRenderSettings.mapNavigation3DBuildingsEnabled);
    settingsPrefs.end();
    break;
  case map_profile_protocol::MAP_NAVIGATION_ROTATION_SETTING_ID:
    mapRenderSettings.mapNavigationRotationMode =
        map_profile_protocol::navigationRotation(settingValue);
    settingsPrefs.begin("mapSettings", false);
    map_profile_persistence::persistNavigationRotation(
        settingsPrefs, mapRenderSettings.mapNavigationRotationMode);
    settingsPrefs.end();
    break;
  case map_profile_protocol::MAP_NAVIGATION_BATTERY_SAVING_SETTING_ID: {
    if (!supportsNavigationMotion || settingValue < 0 || settingValue > 1)
      return;
    const bool enabled = settingValue == 1;
    if (mapNavigationBatterySavingEnabled() == enabled)
      return;
    if (!settingsPrefs.begin("mapSettings", false))
      return;
    const bool saved = settingsPrefs.putBool("navBattery", enabled) == 1;
    settingsPrefs.end();
    if (saved) {
      navigationBatterySaving.store(enabled);
      requestMapRender(map_render_policy::Reason::Style);
    }
    return;
  }
  case map_profile_protocol::MAP_THEME_SETTING_ID: {
    if (!map_visual_style::kSupportsThemes ||
        !map_visual_style::isTheme(settingValue))
      return;
    const auto theme = map_visual_style::themeFromValue(settingValue);
    if (mapRenderSettings.mapTheme == theme)
      return;
    if (!settingsPrefs.begin("mapSettings", false))
      return;
    const bool saved =
        settingsPrefs.putUChar("mapTheme", static_cast<uint8_t>(theme)) == 1;
    settingsPrefs.end();
    if (!saved)
      return;
    mapRenderSettings.mapTheme = theme;
    break;
  }
  default:
    Serial.printf("BLE Settings: Unknown setting ID %d from %s\n", settingId,
                  source == nullptr ? "unknown" : source);
    return;
  }

  if (map_setting_redraw_policy::invalidatesMap(settingId)) {
    requestMapRender(map_setting_redraw_policy::changesZoom(settingId)
                         ? map_render_policy::Reason::Zoom
                         : map_render_policy::Reason::Style);
  }
  const bool changesScreenDocument =
      (settingId >= 1 && settingId <= 3) || settingId == 6 ||
      (settingId >= 7 && settingId <= 10) || settingId == 13 ||
      settingId == 14 || (settingId >= 16 && settingId <= 22) ||
      settingId == map_profile_protocol::MAP_NAVIGATION_ROTATION_SETTING_ID ||
      (settingId >=
           map_profile_protocol::MAP_NAVIGATION_BIRDS_EYE_SETTING_ID &&
       settingId <=
           map_profile_protocol::MAP_NAVIGATION_3D_BUILDINGS_SETTING_ID);
  if (changesScreenDocument)
    screen_configuration::noteLegacySettingsChanged(millis(), settingId);
}

static void handleMapSettingPayload(const uint8_t *data, size_t len,
                                    const char *source) {
  power_metrics::noteBlePacket(power_metrics::BlePacketClass::Settings);
  map_setting_packet::Packet packet;
  if (!map_setting_packet::decode(data, len, packet)) {
    Serial.printf("BLE: Rejected %s map setting: expected exactly 5 bytes\n",
                  source == nullptr ? "unknown" : source);
    return;
  }

  handleMapSetting(packet.settingId, packet.value, source);
}

static void processPendingMapInputs() {
  if (pendingMapInputMutex == nullptr ||
      pendingMapInputCount.load(std::memory_order_acquire) == 0) {
    return;
  }

  auto takeSlot = [](PendingMapInput &slot) {
    PendingMapInput input{};
    if (xSemaphoreTake(pendingMapInputMutex, portMAX_DELAY) != pdTRUE) {
      return input;
    }
    if (slot.pending) {
      input = slot;
      slot = {};
      pendingMapInputCount.fetch_sub(1, std::memory_order_release);
    }
    xSemaphoreGive(pendingMapInputMutex);
    return input;
  };

  auto processInput = [](PendingMapInput input) {
    if (!input.pending) {
      return false;
    }
    if (!lookupLink(input.source.link).owns(input.source) ||
        (input.type != PendingMapInputType::Setting &&
         input.payloadGeneration != ridePayloadGeneration.load(std::memory_order_acquire))) {
      free(input.data);
      return false;
    }

    const char *source = input.fallback ? "fallback" : "native";
#if FIRMWARE_DIAGNOSTICS && defined(DEVICE_REMOTE_DEBUG) && DEVICE_REMOTE_DEBUG
    const uint32_t ownerStartedUs = micros();
    const uint32_t ownerStartedMs = millis();
#endif
    switch (input.type) {
    case PendingMapInputType::Route:
      handleRouteGeometryPayload(input.data, input.length, source);
      break;
    case PendingMapInputType::Gps:
      handleGpsPayload(input.data, input.length, source, input.gpsArrivals,
                       input.payloadGeneration, input.source);
      break;
    case PendingMapInputType::Setting:
      handleMapSettingPayload(input.data, input.length, source);
      break;
    }
#if FIRMWARE_DIAGNOSTICS && defined(DEVICE_REMOTE_DEBUG) && DEVICE_REMOTE_DEBUG
    if (input.timingSession != 0) {
      renderer_diagnostics::DeliveryOwnerTiming value{};
      value.session = input.timingSession;
      value.ordinal = input.timingOrdinal;
      value.channel = input.type == PendingMapInputType::Route ? 1 : 2;
      value.startedAtMs = ownerStartedMs;
      value.mailboxAgeUs = ownerStartedUs - input.admittedAtUs;
      value.processingUs = micros() - ownerStartedUs;
      renderer_diagnostics::noteDeliveryOwner(value);
    }
#endif
    free(input.data);
    return true;
  };

  struct PendingRouteWork {
    PendingMapInput input{};
    PendingRouteRideDelivery delivery{};
  };
  auto takeRoute = []() {
    PendingRouteWork work{};
    if (xSemaphoreTake(pendingMapInputMutex, portMAX_DELAY) != pdTRUE) {
      return work;
    }
    if (pendingRouteInput.pending) {
      work.input = pendingRouteInput;
      work.delivery = pendingRouteRideDelivery;
      pendingRouteInput = {};
      pendingRouteRideDelivery = {};
      pendingMapInputCount.fetch_sub(1, std::memory_order_release);
    }
    xSemaphoreGive(pendingMapInputMutex);
    return work;
  };

  const PendingRouteWork route = takeRoute();
  bool routeApplied = false;
  if (!route.delivery.pending) {
    routeApplied = processInput(route.input);
  } else if (route.input.pending && deviceOwnershipReady &&
             deviceOwnershipMutex != nullptr &&
             xSemaphoreTake(deviceOwnershipMutex, portMAX_DELAY) == pdTRUE) {
    // Serialize the final lease check and the empty-route mutation against
    // lease release or transfer. Once this lock is released, a later release
    // is ordered after the accepted clear rather than racing ahead of it.
    const uint32_t leaseGeneration =
        deviceOwnership.rideLeaseGeneration(millis());
    if (ride_delivery_protocol::leaseMatches(
            route.delivery.leaseGeneration, leaseGeneration)) {
      routeApplied = processInput(route.input);
    } else {
      free(route.input.data);
    }
    xSemaphoreGive(deviceOwnershipMutex);
  } else if (route.input.pending) {
    free(route.input.data);
  }
  if (routeApplied && route.delivery.pending) {
    noteRideDeliveryMember(route.delivery.member(), route.delivery.result,
                           route.delivery.leaseGeneration);
  }
  processInput(takeSlot(pendingGpsInput));
  // Bound each UI turn even when callbacks continuously refill settings.
  // Round-robin selection also prevents a busy low ID starving older slots.
  constexpr size_t kSettingsPerTurn = 4;
  constexpr size_t kScreenMask = 13;
  constexpr size_t kDefaultScreen = 14;
  auto takeSettingLocked = [](size_t id) {
    pendingSettingMask[id / 8] &= static_cast<uint8_t>(~(1U << (id % 8)));
    PendingMapInput input = pendingSettingInputs[id];
    pendingSettingInputs[id] = {};
    pendingMapInputCount.fetch_sub(1, std::memory_order_release);
    return input;
  };
  static size_t nextSettingId = 0; // Main-loop owner only.
  for (size_t applied = 0; applied < kSettingsPerTurn; ++applied) {
    PendingMapInput input{}, screenMask{};
    if (xSemaphoreTake(pendingMapInputMutex, portMAX_DELAY) != pdTRUE) {
      break;
    }
    for (size_t offset = 0; offset < MAP_SETTING_SLOT_COUNT; ++offset) {
      const size_t id = (nextSettingId + offset) % MAP_SETTING_SLOT_COUNT;
      const uint8_t bit = static_cast<uint8_t>(1U << (id % 8));
      if ((pendingSettingMask[id / 8] & bit) == 0) continue;
      if (pendingSettingInputs == nullptr) {
        pendingSettingMask[id / 8] &= static_cast<uint8_t>(~bit);
        break;
      }
      // A turn can start between the mask and its default. Normalizing the
      // default against the old mask would persist the wrong fallback. Take
      // both slots under this lock so a refill cannot starve the default.
      if (id == kDefaultScreen && pendingSettingInputs[kScreenMask].pending) {
        if (applied + 1 == kSettingsPerTurn) break;
        screenMask = takeSettingLocked(kScreenMask);
      }
      input = takeSettingLocked(id);
      nextSettingId = (id + 1) % MAP_SETTING_SLOT_COUNT;
      break;
    }
    xSemaphoreGive(pendingMapInputMutex);
    if (!input.pending) break;
    if (screenMask.pending) {
      processInput(screenMask);
      ++applied;
    }
    processInput(input);
  }
  if (pendingMapInputCount.load(std::memory_order_acquire) != 0) {
    ui_scheduler::notify(ui_scheduler::WakeReason::Ble);
  }
}

// ============================================================================
// NimBLE Callbacks
// ============================================================================

class ScopedNimbleCallback {
public:
  TaskHandle_t previousTask = nullptr;

  explicit ScopedNimbleCallback(ble_gap_conn_desc *desc) {
    portENTER_CRITICAL(&idleAdmissionMux);
    shutdownWritesInFlight.fetch_add(1);
    portEXIT_CRITICAL(&idleAdmissionMux);
    previousTask = nimbleCallbackTask.exchange(
        xTaskGetCurrentTaskHandle(), std::memory_order_acq_rel);
    const uint16_t connectionHandle = desc ? desc->conn_handle : BLE_HS_CONN_HANDLE_NONE;
    NimBLEServer *server = NimBLEDevice::getServer();
    if (connectionHandle != BLE_HS_CONN_HANDLE_NONE && server != nullptr) {
      const uint16_t peerMtu = server->getPeerMTU(connectionHandle);
      if (peerMtu >= 23) {
        withLinkRegistry(portMAX_DELAY, [&](Registry &r) {
          r.update(r.find(connectionHandle), [peerMtu](Link &s) { s.mtu = peerMtu; });
        });
      }
    }
  }
  ~ScopedNimbleCallback() {
    nimbleCallbackTask.store(previousTask, std::memory_order_release);
    completedBleWrites.fetch_add(1);
    shutdownWritesInFlight.fetch_sub(1);
  }
};

static bool handleFirmwareMaintenancePayload(
    const std::string &value, NimBLECharacteristic *statusCharacteristic,
    bool scopedWatchSession, const char *source) {
  if (!firmware_maintenance::active()) {
    return false;
  }

  if (scopedWatchSession) {
    Serial.printf(
        "BLE maintenance: rejected transfer command from scoped Watch on %s\n",
        source);
    return true;
  }
  if (hasPrefix(value, "DTRN")) {
    power_metrics::noteBlePacket(power_metrics::BlePacketClass::Transfer);
    if (requireAuthenticated("maintenance device transfer control")) {
      handleGenericTransferControlPayload(
          reinterpret_cast<const uint8_t *>(value.data()) + 4,
          value.length() - 4, statusCharacteristic);
    }
    return true;
  }
  if (hasPrefix(value, "DSTS")) {
    power_metrics::noteBlePacket(power_metrics::BlePacketClass::Transfer);
    if (requireAuthenticated("firmware status")) {
      // A hotspot start may have suspended this owner's HTTP token when BLE
      // briefly disconnected. Rebinding issues a fresh token before DSTS is
      // reported; bindAuthenticatedBleSession records any ownership conflict.
      // Inside a transfer's link-loss grace window the rebind keeps the token.
      rebindTransferAfterLinkGrace();
      deviceTransferHttp.bindAuthenticatedBleSession(
          currentAuthenticatedTransferSessionId());
      queueTransferControl(ble_transfer::Action::None,
                           ble_transfer::NotifyGeneric);
    }
    return true;
  }
  if (handleDeviceCapabilitiesCommand(value, statusCharacteristic,
                                      "maintenance device capabilities")) {
    power_metrics::noteBlePacket(power_metrics::BlePacketClass::Control);
    return true;
  }
  Serial.printf("BLE maintenance: rejected non-transfer payload on %s\n",
                source);
  return true;
}

class MyMaintenanceRejectedCharacteristicCallbacks
    : public NimBLECharacteristicCallbacks {
public:
  void onWrite(NimBLECharacteristic *) override {
    HostActivityScope activity("maintenance_rejected");
    ScopedNimbleCallback callbackScope(nullptr);
    if (shutdownWritesClosed.load()) return;
    Serial.println(
        "BLE maintenance: rejected write to inactive riding characteristic");
  }
};

// The owner's transport may survive a loss only via the existing transfer
// grace policy. Neither Watch nor media events enter this function.
static void endOwnerTransport(bool requested) {
  const bool suspendedFirmwareTransfer =
      firmware_maintenance::active() &&
      deviceTransferHttp.suspendFirmwareAuthenticatedBleSession();
  // A map or diagnostics transfer keeps its token, generation, listener and
  // in-flight client for a short grace window: the owner's link comes back
  // within seconds after a supervision timeout and only the owner can
  // authenticate. process() runs the fail-closed teardown unchanged when
  // the window expires without a rebind.
  // Only the owner's own link, lost without the firmware asking (no local
  // cause: not the unauthenticated deadline, not an ownership revocation),
  // opens a window; a later disconnect inside an open window keeps that
  // window's deadline instead of restarting it.
  const bool firmwareRequestedDisconnect =
      requested;
  const transfer_link_grace_policy::LinkLoss linkLoss =
      (suspendedFirmwareTransfer || firmware_maintenance::active())
          ? transfer_link_grace_policy::LinkLoss::TearDown
          : deviceTransferHttp.suspendOwnerBleSessionForLinkLoss(
                millis(), true,
                firmwareRequestedDisconnect);
  const bool transferLinkGrace =
      linkLoss != transfer_link_grace_policy::LinkLoss::TearDown;
  if (linkLoss == transfer_link_grace_policy::LinkLoss::Started) {
    recordTransferLinkGrace("started",
                            transfer_link_grace_policy::graceMs);
  }
  if (!suspendedFirmwareTransfer && !transferLinkGrace)
    deviceTransferHttp.clearAuthenticatedBleSession();
  // A grace interval preserves an active service, never an old queued start.
  if (transferLinkGrace) (void)pendingTransferControl.take();
  resetScreenConfigurationTransport();
  if (!suspendedFirmwareTransfer && !transferLinkGrace) {
    queueTransferControl(ble_transfer::Action::DisableOnBleDisconnect,
                         ble_transfer::NotifyNone);
  }
  if (firmware_maintenance::active() && !suspendedFirmwareTransfer) {
    // A disconnect while the listener is still starting has no session to
    // suspend. Credentials and any partial transfer were revoked above; keep
    // maintenance alive so the owner can reconnect and read the startup
    // failure from DSTS instead of losing it in an immediate normal reboot.
    (void)ride_diagnostics::record(
        ride_diagnostics::Level::Warning, "transfer",
        "maintenance_ble_detached", "{}");
  }
  diagnosticsLiveRequested.store(false);
  diagnosticsLiveBoot.store(0);
  diagnosticsLiveAfter.store(0);
  diagnosticsLiveLastRequest.store(0);
  if (finishDestinationRequestIfPending()) {
    const auto status = getDestinationPickerStatusSnapshot();
    setDestinationPickerStatus(DestinationPickerStatusCode::Failed,
                               status.generation, status.token,
                               i18n::Text::NavigationOpenApp);
  }
}

static void resetOwnerCapabilities() {
  bleSessionUsesIndependentMapProfiles = false;
  bleSessionSupportsStreetLabels = false;
  bleSessionSupports3DBuildings = false;
  bleSessionSupportsMapNavigationOrientation = false;
  bleSessionSupportsExplicitInvalidGpsHeading.store(false,
                                                    std::memory_order_release);
  bleSessionSupportsRendererDiagnostics.store(false,
                                              std::memory_order_release);
  bleSessionSupportsRendererBenchmarkSample.store(
      false, std::memory_order_release);
  bleSessionSupportsRideDiagnostics.store(false,
                                          std::memory_order_release);
  bleSessionSupportsWorkoutZones.store(false, std::memory_order_release);
  bleSessionSupportsRideDeliveryAck.store(false,
                                           std::memory_order_release);
#if defined(FIRMWARE_DIAGNOSTICS) && FIRMWARE_DIAGNOSTICS
#if FIRMWARE_DIAGNOSTICS
  bleSessionSupportsWorldRadio.store(false,
                                     std::memory_order_release);
#endif
#if defined(FIRMWARE_DIAGNOSTICS) && FIRMWARE_DIAGNOSTICS
  world_radio_runtime::reset();
#endif
#endif
  lastRendererMetricsRequestMs.store(0, std::memory_order_release);
  lastRendererWindowRequestMs.store(0, std::memory_order_release);
  lastRendererWindowRequestProfile.store(
      renderer_diagnostics_ble_protocol::CURRENT_PROFILE,
      std::memory_order_release);
  clearRendererWindowRequest();
  phoneBatteryLevelPercent = -1;
  phoneBatteryCharging = false;
  bleSessionSupportsGroupRiders.store(false);
  bleSessionSupportsRouteElevation.store(false);
  bleSessionSupportsRouteReferenceTrack.store(false);
  if (destinationCatalogReassemblerMutex &&
      xSemaphoreTake(destinationCatalogReassemblerMutex, pdMS_TO_TICKS(100)) == pdTRUE) {
    destinationCatalogReassembler.reset();
    xSemaphoreGive(destinationCatalogReassemblerMutex);
  }
}

static void refreshLinkAdvertising() {
  using ble_session_policy::Advertising;
  static Advertising applied = Advertising::Off;
  auto *radio = NimBLEDevice::getAdvertising();
  if (!radio || !ble_hs_synced()) return;
  const auto mode = desiredAdvertising();
  const bool active = ble_gap_adv_active() != 0;
  if (mode == Advertising::Off || ownershipRestartRequested.load() ||
      shutdownWritesClosed.load(std::memory_order_acquire)) {
    if (active) NimBLEDevice::stopAdvertising();
    applied = Advertising::Off;
    return;
  }
  if (active && mode == applied && !ownershipAdvertisingDirty.load()) return;
  if (active) NimBLEDevice::stopAdvertising();
  if (ownershipAdvertisingDirty.load()) applyOwnershipAdvertisingData();
  if (BICINO_TWO_LINK) {
    const bool slow = mode == Advertising::Slow;
    radio->setMinInterval(slow ? ble_session_policy::kSlowMin : 160);
    radio->setMaxInterval(slow ? ble_session_policy::kSlowMax : 320);
  }
  if (NimBLEDevice::startAdvertising()) applied = mode;
}

// All GAP actions run on NimBLE's host task. The UI only posts an event.
// This avoids calling the stack while a registry mutex is held, and the
// second handle check is serialized with connect, sign-in and disconnect.
static ble_npl_event linkPolicyEvent;
static std::atomic<bool> linkPolicyScheduled{false};

static void applyLinkPolicy(ble_npl_event *) {
  linkPolicyScheduled.store(false);
  serviceMediaPolicy();
  Registry::Slots links;
  withLinkRegistry(portMAX_DELAY, [&](Registry &r) { links = r.slots(); });
  auto *server = NimBLEDevice::getServer();
  const uint32_t now = millis();
  for (const auto &link : links) {
    if (!link.connected || !server) continue;
    if (!link.closing || static_cast<int32_t>(now - link.closeAt) < 0) continue;
    bool current = false;
    withLinkRegistry(portMAX_DELAY, [&](Registry &r) {
      if (!r.isCurrent(link, ble_link_snapshot::Scope::Session)) return;
      r.update(link, [&](Link &slot) {
        if (!slot.closing) return;
        current = true;
        slot.closeAt = now + 1000; // Retry only if GAP never confirms the end.
      });
    });
    if (current) server->disconnect(link.handle);
  }
  if (advertisingChanged.exchange(false) || ownershipAdvertisingDirty.load())
    refreshLinkAdvertising();
}

static void scheduleLinkPolicy() {
  if (!linkPolicyScheduled.exchange(true))
    ble_npl_eventq_put(nimble_port_get_dflt_eventq(), &linkPolicyEvent);
}

static bool reserveShutdownLinkSlot(uint8_t maxLinks) {
  bool reserved = false;
  portENTER_CRITICAL(&idleAdmissionMux);
  reserved = !shutdownWritesClosed.load() && idleShutdownLink.reserve(maxLinks);
  portEXIT_CRITICAL(&idleAdmissionMux);
  return reserved;
}

static void finishShutdownLinkAdmission(bool accepted) {
  portENTER_CRITICAL(&idleAdmissionMux);
  idleShutdownLink.finishAdmission(accepted);
  portEXIT_CRITICAL(&idleAdmissionMux);
}

static bool beginShutdownLinkDisconnect() {
  bool tracked = false;
  portENTER_CRITICAL(&idleAdmissionMux);
  tracked = idleShutdownLink.beginDisconnect();
  portEXIT_CRITICAL(&idleAdmissionMux);
  return tracked;
}

static void finishShutdownLinkDisconnect(uint32_t nowMs) {
  portENTER_CRITICAL(&idleAdmissionMux);
  idleShutdownLink.finishDisconnect(nowMs);
  portEXIT_CRITICAL(&idleAdmissionMux);
}

class MyBLEServerCallbacks : public NimBLEServerCallbacks {
public:
  BLENavigationServer *server;
  explicit MyBLEServerCallbacks(BLENavigationServer *srv) : server(srv) {}
  // NimBLE-Arduino calls both overloads. Only the one with the descriptor
  // owns a lifecycle event.
  static void resetRadioObservation() {
#if BLE_RADIO_CHARACTERIZATION
    radioRequestedConnectionProfile.store(
        static_cast<uint8_t>(ble_radio_policy::ConnectionProfile::Unset),
        std::memory_order_release);
#endif
    portENTER_CRITICAL(&radioDebugMux);
#if BLE_RADIO_CHARACTERIZATION
    radioDebugSnapshot.requestedConnectionProfile =
        ble_radio_policy::ConnectionProfile::Unset;
#endif
    radioDebugSnapshot.connectionParametersValid = false;
    portEXIT_CRITICAL(&radioDebugMux);
  }

  void onConnect(NimBLEServer *) override {}
  void onDisconnect(NimBLEServer *) override {}

  void onConnect(NimBLEServer *stack, ble_gap_conn_desc *desc) override {
    HostActivityScope activity("connect");
    if (!desc || callbackLink(desc->conn_handle).connected) return;
    const uint8_t maxLinks =
        twoLinkAvailable.load() ? ble_link_snapshot::kMaxLinks : 1;
    if (!reserveShutdownLinkSlot(maxLinks)) {
      Serial.printf("BLE: Rejecting connection handle=%u (busy or shutting down)\n",
                    desc->conn_handle);
      stack->disconnect(desc->conn_handle);
      return;
    }
    Link link;
    const uint32_t now = millis();
    if (!ownershipRestartRequested.load() && deviceOwnershipMutex != nullptr &&
        notificationTransportMutex != nullptr &&
        !shutdownWritesClosed.load(std::memory_order_acquire) &&
        takeOwnershipMutex(pdMS_TO_TICKS(250), "link_open")) {
      if (!ownershipRestartRequested.load() &&
          !shutdownWritesClosed.load(std::memory_order_acquire)) {
        withLinkRegistry(portMAX_DELAY, [&](Registry &r) {
          link = r.admit(desc->conn_handle, now, peerKey(desc->peer_id_addr),
                         deviceOwnershipReady && twoLinkAvailable.load());
          if (link.connected && deviceOwnershipReady && !deviceOwnership.openLink(link)) {
            r.remove(link);
            link = {};
          }
        });
      }
      xSemaphoreGive(deviceOwnershipMutex);
    }
    if (!link.connected) {
      Serial.printf(
          "BLE: Rejecting connection handle=%u (busy, shutting down or ownership reset unavailable)\n",
          desc->conn_handle);
      stack->disconnect(desc->conn_handle);
      finishShutdownLinkAdmission(false);
      return;
    }
    if (!server->connected) resetRadioObservation();
    server->connected = true;
    recordConnectionParameters(*desc, now);
    bleDebugStats.update([now](BLEDebugStats &stats) {
      stats.connected = true;
      ++stats.connectCount;
      stats.lastConnectMs = now;
    });
    ride_diagnostics::record(ride_diagnostics::Level::Info, "ble", "connected", "{}");
    extendTransferLinkGraceForConnect(millis());
    queueOwnershipUiUpdate();
    refreshLinkAdvertising();
    ui_scheduler::notify(ui_scheduler::WakeReason::Ble);
    finishShutdownLinkAdmission(true);
  }

  void onMTUChange(uint16_t mtu, ble_gap_conn_desc *desc) override {
    if (!desc || mtu < 23) return;
    withLinkRegistry(portMAX_DELAY, [&](Registry &r) {
      r.update(r.find(desc->conn_handle), [mtu](Link &s) { s.mtu = mtu; });
    });
  }

  void onDisconnect(NimBLEServer *, ble_gap_conn_desc *desc) override {
    HostActivityScope activity("disconnect");
    if (!desc) return;
    const Link link = callbackLink(desc->conn_handle);
    if (!link.connected) return;
    const bool trackedDisconnect = beginShutdownLinkDisconnect();
    const uint32_t now = millis();
    const auto reason = lastGapDisconnectHandle.exchange(BLE_HS_CONN_HANDLE_NONE)
                           == link.handle ? lastGapDisconnectReason.load() : 0;
    const bool lostWriter = link.writer && !link.closing;
    if (lostWriter) fastRecoveryStartedMs.store(now ? now : 1);
    // No new event can reuse the handle until this host callback returns.
    // Ownership never calls GAP or waits for a registry-held callback.
    xSemaphoreTake(deviceOwnershipMutex, portMAX_DELAY);
    if (deviceOwnershipReady) deviceOwnership.closeLink(link, now);
    withLinkRegistry(portMAX_DELAY, [&](Registry &r) {
      r.remove(link);
      server->connected = r.count() != 0;
    });
    retireLinkNotifications(link);
    auto changed = WriterChange::None;
    if (deviceOwnershipReady) {
      publishSessionsLocked(now);
      changed = publishWriterLocked(now);
    }
    xSemaphoreGive(deviceOwnershipMutex);
    writerChanged(changed);
    if (link.role == LinkRole::Owner) {
      endOwnerTransport(link.localCause != 0);
      resetOwnerCapabilities();
    }
    music_bond::linkClosed(link);
    apple_media::linkClosed(link);
    publishMedia();
    if (!server->connected) {
      pendingAuthNonce[0] = '\0';
      resetRadioObservation();
#if BLE_RADIO_CHARACTERIZATION
      applyCharacterizationAdvertisingMode(
          ble_radio_policy::AdvertisingMode::Fast, false);
#endif
    }
    bleDebugStats.update([this, now](BLEDebugStats &stats) {
      stats.connected = server->connected;
      ++stats.disconnectCount;
      stats.lastDisconnectMs = now;
    });
    char fields[ble_disconnect_diagnostics::FIELDS_CAPACITY] = {};
    const int written = ble_disconnect_diagnostics::formatFields(
        fields, sizeof(fields), reason, now - link.startMs, link.signedIn(),
        ble_disconnect_diagnostics::localCauseFromValue(link.localCause));
    ride_diagnostics::record(ride_diagnostics::Level::Info, "ble", "disconnected",
        written > 0 && static_cast<size_t>(written) < sizeof(fields) ? fields : "{}");
    queueOwnershipUiUpdate();
    refreshLinkAdvertising();
    ui_scheduler::notify(ui_scheduler::WakeReason::Ble);
    // Keep the link busy through teardown and the advertising refresh.
    if (trackedDisconnect) finishShutdownLinkDisconnect(millis());
  }
};

static void recordSubscription(ble_gap_conn_desc *desc, uint16_t mask, uint16_t value) {
  if (!desc) return;
  withLinkRegistry(portMAX_DELAY, [&](Registry &r) {
    r.update(r.find(desc->conn_handle), [&](Link &s) {
      if (value & 1U) s.subscriptions |= mask;
      else s.subscriptions &= ~mask;
    });
  });
}

class MyNavCharacteristicCallbacks : public NimBLECharacteristicCallbacks {
public:
  void onSubscribe(NimBLECharacteristic *, ble_gap_conn_desc *desc,
                   uint16_t subscriptions) override {
    recordSubscription(desc, kNavigationSubscription, subscriptions);
  }
  void onWrite(NimBLECharacteristic *pChar, ble_gap_conn_desc *desc) override {
    HostActivityScope activity("nav");
    ScopedNimbleCallback callbackScope(desc);
    if (desc == nullptr) return;
    const Link source = callbackLink(desc->conn_handle);
    if (!source.connected || source.closing) return;
    if (shutdownWritesClosed.load()) return;
    const std::string frame = pChar->getValue();
    if (frame.empty()) {
      return;
    }
    std::string value;
    bool scopedWatchSession = false;
    if (!decodeProtectedCommand(
            source, device_ownership::AuthenticatedChannel::Navigation, frame, value,
            "navigation characteristic", &scopedWatchSession)) {
      return;
    }

    if (scopedWatchSession && value.size() == 5 && hasPrefix(value, "CAPS")) {
      notifyDeviceCapabilities(pChar, true, static_cast<uint8_t>(value[4]),
                               lookupLink(source));
      return;
    }

    if (handleFirmwareMaintenancePayload(value, pChar, scopedWatchSession,
                                         "navigation characteristic")) {
      return;
    }

    ride_delivery_protocol::CommandMember deliveryMember{};
    const RideDeliveryDecodeResult deliveryDecode = decodeRideDeliveryPayload(
        value, ride_delivery_protocol::CommandType::NavigationClear,
        deliveryMember);
    if (deliveryDecode == RideDeliveryDecodeResult::Rejected)
      return;
    const bool hasDeliveryMember =
        deliveryDecode == RideDeliveryDecodeResult::Decoded;
    uint32_t deliveryLeaseGeneration = 0;
    if (hasDeliveryMember &&
        !admitRideDeliveryMember(deliveryMember,
                                 deliveryLeaseGeneration)) {
      return;
    }
    if (hasDeliveryMember) {
      if (deliveryMember.memberCount != 2 ||
          deliveryMember.memberIndex != 1 ||
          deliveryMember.payloadLength != sizeof(kNavigationIdlePacket) - 1 ||
          std::memcmp(deliveryMember.payload, kNavigationIdlePacket,
                      sizeof(kNavigationIdlePacket) - 1) != 0) {
        noteRideDeliveryMember(
            deliveryMember, ride_delivery_protocol::Result::Malformed,
            deliveryLeaseGeneration);
        return;
      }
      value.assign(reinterpret_cast<const char *>(deliveryMember.payload),
                   deliveryMember.payloadLength);
    }

    if (scopedWatchSession &&
        !scoped_watch_payload_policy::allowsNavigationPayload(
            reinterpret_cast<const uint8_t *>(value.data()), value.size())) {
      bleDebugStats.updateWith([](BLEDebugStats &stats) {
        ++stats.rejectedUnauthenticatedCount;
        stats.lastRejectedUnauthenticatedMs = millis();
      });
      Serial.println(
          "BLE: Rejected privileged multiplexed command from scoped Watch");
      if (hasDeliveryMember) {
        noteRideDeliveryMember(
            deliveryMember, ride_delivery_protocol::Result::Unauthorized,
            deliveryLeaseGeneration);
      }
      return;
    }

#if defined(FIRMWARE_DIAGNOSTICS) && FIRMWARE_DIAGNOSTICS
    if (value.size() >= 4 &&
        std::memcmp(value.data(),
                    ride_ble_protocol_generated::WORLD_RADIO_STATUS_MAGIC,
                    4) == 0) {
      power_metrics::noteBlePacket(power_metrics::BlePacketClass::Control);
      if (!requireAuthenticated("world radio status") ||
          !bleSessionSupportsWorldRadio.load(std::memory_order_acquire)) {
        return;
      }
#if defined(FIRMWARE_DIAGNOSTICS) && FIRMWARE_DIAGNOSTICS
      if (!world_radio_runtime::ingestStatus(
              reinterpret_cast<const uint8_t *>(value.data()), value.size())) {
        Serial.println("BLE World Radio: rejected malformed or stale status");
      } else {
        ui_scheduler::notify(ui_scheduler::WakeReason::Ble);
      }
#endif
      return;
    }
#endif

    if (route_elevation_protocol::hasFrameMagic(
            reinterpret_cast<const uint8_t *>(value.data()), value.size())) {
      // Builds without the Elevation screen never advertise the capability
      // and drop ELV1 frames here, before any other parser sees them.
      if constexpr (route_elevation_config::ENABLED) {
        // Owner-only: scoped Watch sessions are default-denied above and
        // never relay elevation profiles.
        if (scopedWatchSession || !requireAuthenticated("route elevation") ||
            !bleSessionSupportsRouteElevation.load(std::memory_order_acquire)) return;
        power_metrics::noteBlePacket(power_metrics::BlePacketClass::Control);
        route_elevation_runtime::ingest(reinterpret_cast<const uint8_t *>(value.data()),
                                        value.size(), millis());
        std::array<uint8_t, route_elevation_protocol::ACK_BYTES> acknowledgement{};
        while (route_elevation_runtime::takeAcknowledgement(acknowledgement)) {
          notifyAuthenticatedNavigation(pChar, acknowledgement.data(), acknowledgement.size());
        }
        ui_scheduler::notify(ui_scheduler::WakeReason::Ble);
      }
      return;
    }

    if (route_reference_track_protocol::hasFrameMagic(
            reinterpret_cast<const uint8_t *>(value.data()), value.size())) {
      // Owner-only replaceable state: scoped Watch rides keep the single
      // guidance line. Builds without the feature never advertise it and
      // compile none of it; their frames end here.
      if constexpr (device_capabilities_protocol::ROUTE_REFERENCE_TRACK_ENABLED) {
        if (scopedWatchSession || !requireAuthenticated("route reference track") ||
            !bleSessionSupportsRouteReferenceTrack.load(std::memory_order_acquire))
          return;
        power_metrics::noteBlePacket(power_metrics::BlePacketClass::Route);
        applyRouteReferenceTrackFrame(
            reinterpret_cast<const uint8_t *>(value.data()), value.size());
      }
      return;
    }

    if (value.size() >= 4 && std::memcmp(value.data(), "GRUP", 4) == 0) {
      if (scopedWatchSession || !requireAuthenticated("group riders") ||
          !bleSessionSupportsGroupRiders.load(std::memory_order_acquire)) return;
      uint8_t acknowledgement[17] = {};
      if (social_riders::ingest(reinterpret_cast<const uint8_t *>(value.data()), value.size(), acknowledgement)) {
        notifyAuthenticatedNavigation(pChar, acknowledgement, sizeof(acknowledgement));
        ui_scheduler::notify(ui_scheduler::WakeReason::Ble);
      }
      return;
    }

    if (handleDestinationPickerPayload(value, "destination picker")) {
      power_metrics::noteBlePacket(power_metrics::BlePacketClass::Control);
      return;
    }

    if (handleRendererDiagnosticsCommand(
            value, "renderer diagnostics fallback")) {
      return;
    }

    if (value.size() == ride_automation_protocol::FALLBACK_PREFIX_SIZE +
                            ride_automation_protocol::FRAME_SIZE &&
        std::memcmp(value.data(), ride_automation_protocol::FALLBACK_PREFIX,
                    ride_automation_protocol::FALLBACK_PREFIX_SIZE) == 0) {
      if (!admitRideAutomationFrame(
              reinterpret_cast<const uint8_t *>(value.data()) +
                  ride_automation_protocol::FALLBACK_PREFIX_SIZE,
              ride_automation_protocol::FRAME_SIZE))
        Serial.println("BLE Ride Automation: rejected navigation fallback frame");
      return;
    }

    if (hasPrefix(value, workout_telemetry_protocol::FALLBACK_PREFIX)) {
      handleWorkoutTelemetryPayload(
          reinterpret_cast<const uint8_t *>(value.data()) +
              workout_telemetry_protocol::FALLBACK_PREFIX_SIZE,
          value.length() - workout_telemetry_protocol::FALLBACK_PREFIX_SIZE,
          "fallback");
      return;
    }

    if (hasPrefix(value, "MAPR")) {
      if (!requireAuthenticated("fallback route geometry")) {
        power_metrics::noteBlePacket(power_metrics::BlePacketClass::Route);
        return;
      }
      queueMapInput(source.recipient(), PendingMapInputType::Route,
                    (const uint8_t *)value.data() + 4, value.length() - 4,
                    "fallback");
      return;
    }

    if (hasPrefix(value, "GPSP")) {
      if (!requireAuthenticated("fallback GPS position")) {
        power_metrics::noteBlePacket(power_metrics::BlePacketClass::Gps);
        return;
      }
      queueMapInput(source.recipient(), PendingMapInputType::Gps,
                    (const uint8_t *)value.data() + 4, value.length() - 4,
                    "fallback");
      return;
    }

    if (hasPrefix(value, "MSET")) {
      if (!requireAuthenticated("fallback map setting")) {
        power_metrics::noteBlePacket(power_metrics::BlePacketClass::Settings);
        return;
      }
      queueMapInput(source.recipient(), PendingMapInputType::Setting,
                    (const uint8_t *)value.data() + 4, value.length() - 4,
                    "fallback");
      return;
    }

    if (hasPrefix(value, "MTRN")) {
      power_metrics::noteBlePacket(power_metrics::BlePacketClass::Transfer);
      if (!requireAuthenticated("map transfer control")) {
        return;
      }
      handleMapTransferControlPayload((const uint8_t *)value.data() + 4,
                                      value.length() - 4, pChar);
      return;
    }

    if (hasPrefix(value, "MOPQ|")) {
      if (requireAuthenticated("map operation query"))
        mapTransferHttp.requestOperationStatus(value.substr(5));
      return;
    }

    if (hasPrefix(value, "MSTS")) {
      power_metrics::noteBlePacket(power_metrics::BlePacketClass::Transfer);
      if (!requireAuthenticated("map transfer status")) {
        return;
      }
      queueTransferControl(ble_transfer::Action::None,
                           ble_transfer::NotifyMap);
      return;
    }

    if (hasPrefix(value, "DTRN")) {
      power_metrics::noteBlePacket(power_metrics::BlePacketClass::Transfer);
      if (!requireAuthenticated("device transfer control")) {
        return;
      }
      handleGenericTransferControlPayload((const uint8_t *)value.data() + 4,
                                          value.length() - 4, pChar);
      return;
    }

    if (handleDeviceCapabilitiesCommand(value, pChar,
                                        "device capabilities")) {
      power_metrics::noteBlePacket(power_metrics::BlePacketClass::Control);
      return;
    }

    if (hasPrefix(value, "DSTS")) {
      power_metrics::noteBlePacket(power_metrics::BlePacketClass::Transfer);
      if (!requireAuthenticated("device transfer status")) {
        return;
      }
      queueTransferControl(ble_transfer::Action::None,
                           ble_transfer::NotifyGeneric);
      return;
    }

    if (handleSoundPlayCommand(value, "sound playback", "fallback")) {
      power_metrics::noteBlePacket(power_metrics::BlePacketClass::Audio);
      return;
    }

    if (handlePowerButtonHonkCommand(value, "PWR honk configuration",
                                     "fallback", pChar)) {
      power_metrics::noteBlePacket(power_metrics::BlePacketClass::Audio);
      return;
    }

    power_metrics::noteBlePacket(power_metrics::BlePacketClass::Navigation);
    if (!requireAuthenticated("navigation instruction")) {
      return;
    }

#if FIRMWARE_DIAGNOSTICS
    Serial.printf("BLE Nav received: %u bytes\n", (unsigned)value.length());
#endif
    bleDebugStats.updateWith([](BLEDebugStats &stats) {
      ++stats.navPacketCount;
      stats.lastNavPacketMs = millis();
    });
    parseNavigationData(value);
    if (hasDeliveryMember) {
      noteRideDeliveryMember(deliveryMember,
                             ride_delivery_protocol::Result::Success,
                             deliveryLeaseGeneration);
    }
  }
};

class MyRouteCharacteristicCallbacks : public NimBLECharacteristicCallbacks {
public:
  void onSubscribe(NimBLECharacteristic *, ble_gap_conn_desc *desc,
                   uint16_t subscriptions) override {
    recordSubscription(desc, kRouteSubscription, subscriptions);
  }
  void onWrite(NimBLECharacteristic *pChar, ble_gap_conn_desc *desc) override {
    HostActivityScope activity("route");
    DeliveryCallbackScope timing(1);
    ScopedNimbleCallback callbackScope(desc);
    if (desc == nullptr) return;
    const Link source = callbackLink(desc->conn_handle);
    if (!source.connected || source.closing) return;
    if (shutdownWritesClosed.load()) return;
    timing.setupComplete();
    const std::string frame = pChar->getValue();
    std::string value;
    if (!decodeProtectedCommand(
            source, device_ownership::AuthenticatedChannel::Route, frame, value,
            "route characteristic")) {
      return;
    }
    if (!requireAuthenticated("route geometry")) {
      power_metrics::noteBlePacket(power_metrics::BlePacketClass::Route);
      return;
    }
    timing.authenticated(true);
    ride_delivery_protocol::CommandMember deliveryMember{};
    const RideDeliveryDecodeResult deliveryDecode = decodeRideDeliveryPayload(
        value, ride_delivery_protocol::CommandType::NavigationClear,
        deliveryMember);
    if (deliveryDecode == RideDeliveryDecodeResult::Rejected)
      return;
    const bool hasDeliveryMember =
        deliveryDecode == RideDeliveryDecodeResult::Decoded;
    uint32_t deliveryLeaseGeneration = 0;
    if (hasDeliveryMember &&
        !admitRideDeliveryMember(deliveryMember,
                                 deliveryLeaseGeneration)) {
      return;
    }
    if (hasDeliveryMember &&
        ((deliveryMember.memberCount != 1 &&
          deliveryMember.memberCount != 2) ||
         deliveryMember.memberIndex != 0 ||
         deliveryMember.payloadLength != 0)) {
      noteRideDeliveryMember(deliveryMember,
                             ride_delivery_protocol::Result::Malformed,
                             deliveryLeaseGeneration);
      return;
    }

    const uint8_t *payload = hasDeliveryMember
                                 ? deliveryMember.payload
                                 : reinterpret_cast<const uint8_t *>(
                                       value.data());
    const size_t payloadLength = hasDeliveryMember
                                     ? deliveryMember.payloadLength
                                     : value.length();
    const bool accepted = queueMapInput(
        source.recipient(), PendingMapInputType::Route, payload, payloadLength, "native",
        hasDeliveryMember ? &deliveryMember : nullptr,
        deliveryLeaseGeneration, ride_delivery_protocol::Result::Success,
        &timing);
    if (hasDeliveryMember && !accepted) {
      noteRideDeliveryMember(
          deliveryMember, ride_delivery_protocol::Result::ResourceRejected,
          deliveryLeaseGeneration);
    }
  }
};

class MyGPSCharacteristicCallbacks : public NimBLECharacteristicCallbacks {
public:
  void onWrite(NimBLECharacteristic *pChar, ble_gap_conn_desc *desc) override {
    HostActivityScope activity("gps");
    DeliveryCallbackScope timing(2);
    ScopedNimbleCallback callbackScope(desc);
    if (desc == nullptr) return;
    const Link source = callbackLink(desc->conn_handle);
    if (!source.connected || source.closing) return;
    if (shutdownWritesClosed.load()) return;
    timing.setupComplete();
    const std::string frame = pChar->getValue();
    const uint32_t receivedAtMs = millis();
    std::string value;
    if (!decodeProtectedCommand(
            source, device_ownership::AuthenticatedChannel::Gps, frame, value,
            "GPS characteristic")) {
#if FIRMWARE_DIAGNOSTICS
      renderer_diagnostics::noteGpsAuthentication(false, receivedAtMs);
#endif
      return;
    }
    if (!requireAuthenticated("GPS position")) {
#if FIRMWARE_DIAGNOSTICS
      renderer_diagnostics::noteGpsAuthentication(false, receivedAtMs);
#endif
      power_metrics::noteBlePacket(power_metrics::BlePacketClass::Gps);
      return;
    }
#if FIRMWARE_DIAGNOSTICS
    renderer_diagnostics::noteGpsAuthentication(true, receivedAtMs);
#endif
    timing.authenticated(true);

#if FIRMWARE_DIAGNOSTICS
    const uint8_t *bytes = reinterpret_cast<const uint8_t *>(value.data());
    if (renderer_diagnostics_ble_protocol::hasReplaySamplePrefix(
            bytes, value.length())) {
      renderer_diagnostics::noteReplaySampleDetected(receivedAtMs);
      if (!bleSessionSupportsRendererBenchmarkSample.load(
              std::memory_order_acquire)) {
        renderer_diagnostics::noteReplaySampleUnnegotiated(millis());
        Serial.println(
            "BLE Renderer Diagnostics: unnegotiated replay sample rejected");
        return;
      }
      const auto result =
          renderer_diagnostics_ble_protocol::dispatchReplaySample(
              bytes, value.length(),
              [&timing, &source](const uint8_t *gpsPayload, size_t gpsPayloadLength) {
                const bool accepted = queueMapInput(
                    source.recipient(), PendingMapInputType::Gps, gpsPayload, gpsPayloadLength,
                    "native", nullptr, 0, ride_delivery_protocol::Result::Success,
                    &timing);
                renderer_diagnostics::noteReplayGpsMailbox(accepted, millis());
                return accepted;
              },
              [](const renderer_diagnostics_ble_protocol::RouteMarker &marker) {
                return renderer_diagnostics::noteRouteMarker(
                    marker.fixtureSha256, sizeof(marker.fixtureSha256),
                    marker.sampleIndex, marker.sampleCount, marker.loop,
                    millis());
              });
      const bool decoded =
          result != renderer_diagnostics_ble_protocol::
                        ReplaySampleDispatchResult::Malformed;
      renderer_diagnostics::noteReplaySampleDecoded(decoded, millis());
      if (result == renderer_diagnostics_ble_protocol::
                        ReplaySampleDispatchResult::Malformed) {
        Serial.println(
            "BLE Renderer Diagnostics: malformed replay sample rejected");
        return;
      }
      if (result == renderer_diagnostics_ble_protocol::
                        ReplaySampleDispatchResult::GpsRejected) {
        Serial.println(
            "BLE Renderer Diagnostics: replay GPS sample rejected");
        return;
      }
      if (result == renderer_diagnostics_ble_protocol::
                        ReplaySampleDispatchResult::MarkerRejected) {
        Serial.println(
            "BLE Renderer Diagnostics: replay sample marker rejected");
      }
      return;
    }
#endif

    queueMapInput(source.recipient(), PendingMapInputType::Gps, (const uint8_t *)value.data(),
                  value.length(), "native", nullptr, 0,
                  ride_delivery_protocol::Result::Success, &timing);
  }
};

class MyWorkoutTelemetryCharacteristicCallbacks
    : public NimBLECharacteristicCallbacks {
public:
  void onWrite(NimBLECharacteristic *pChar, ble_gap_conn_desc *desc) override {
    HostActivityScope activity("workout");
    ScopedNimbleCallback callbackScope(desc);
    if (desc == nullptr) return;
    const Link source = callbackLink(desc->conn_handle);
    if (!source.connected || source.closing) return;
    if (shutdownWritesClosed.load()) return;
    const std::string frame = pChar->getValue();
    workout_telemetry_transport::dispatchAuthenticatedNativeFrame(
        frame,
        [&source](const std::string &protectedFrame, std::string &payload) {
          return decodeProtectedCommand(
              source, device_ownership::AuthenticatedChannel::Workout,
              protectedFrame, payload, "workout telemetry characteristic");
        },
        [](const uint8_t *payload, std::size_t length) {
          std::string value(reinterpret_cast<const char *>(payload), length);
          ride_delivery_protocol::CommandMember deliveryMember{};
          const RideDeliveryDecodeResult deliveryDecode =
              decodeRideDeliveryPayload(
                  value, ride_delivery_protocol::CommandType::WorkoutState,
                  deliveryMember);
          if (deliveryDecode == RideDeliveryDecodeResult::Rejected)
            return;
          const bool hasDeliveryMember =
              deliveryDecode == RideDeliveryDecodeResult::Decoded;
          uint32_t deliveryLeaseGeneration = 0;
          if (hasDeliveryMember &&
              !admitRideDeliveryMember(deliveryMember,
                                       deliveryLeaseGeneration)) {
            return;
          }
          if (hasDeliveryMember) {
            const bool zonesNegotiated = (writerLink().clientVersion >= ride_ble_protocol_generated::WORKOUT_ZONES_V1_MINIMUM_CLIENT_VERSION);
            const bool legacyMember = deliveryMember.memberIndex < 3 &&
                deliveryMember.payloadLength > 0 && deliveryMember.payload[0] ==
                    static_cast<uint8_t>(deliveryMember.memberIndex + 1);
            const bool zoneMember = zonesNegotiated && deliveryMember.memberCount == 5 &&
                deliveryMember.memberIndex >= 3 && deliveryMember.payloadLength >= workout_zone_wire::HEADER_BYTES &&
                deliveryMember.payload[0] == workout_zone_wire::FRAME_KIND &&
                deliveryMember.payload[2] == deliveryMember.memberIndex - 2;
            const bool canonicalMember =
                (deliveryMember.memberCount <= 3 || (zonesNegotiated && deliveryMember.memberCount == 5)) &&
                deliveryMember.memberIndex < deliveryMember.memberCount && (legacyMember || zoneMember);
            if (!canonicalMember) {
              noteRideDeliveryMember(
                  deliveryMember, ride_delivery_protocol::Result::Malformed,
                  deliveryLeaseGeneration);
              return;
            }
            payload = deliveryMember.payload;
            length = deliveryMember.payloadLength;
          }
          const workout_telemetry::ApplyResult result =
              handleWorkoutTelemetryPayload(payload, length, "native");
          if (!hasDeliveryMember)
            return;
          using ApplyResult = workout_telemetry::ApplyResult;
          ride_delivery_protocol::Result deliveryResult =
              ride_delivery_protocol::Result::ResourceRejected;
          switch (result) {
          case ApplyResult::Applied:
          case ApplyResult::Cleared:
            deliveryResult = ride_delivery_protocol::Result::Success;
            break;
          case ApplyResult::IgnoredToken:
          case ApplyResult::IgnoredPair:
          case ApplyResult::IgnoredStateRegression:
          case ApplyResult::IgnoredMotionEpoch:
          case ApplyResult::IgnoredMotionSequence:
          case ApplyResult::IgnoredLifecyclePhase:
          case ApplyResult::IgnoredZoneSequence:
            deliveryResult = ride_delivery_protocol::Result::Stale;
            break;
          case ApplyResult::RejectedUnauthenticated:
            deliveryResult = ride_delivery_protocol::Result::Unauthorized;
            break;
          case ApplyResult::RejectedLength:
          case ApplyResult::RejectedKind:
          case ApplyResult::RejectedState:
          case ApplyResult::RejectedToken:
          case ApplyResult::RejectedFlags:
          case ApplyResult::RejectedMetric:
            deliveryResult = ride_delivery_protocol::Result::Malformed;
            break;
          }
          noteRideDeliveryMember(deliveryMember, deliveryResult,
                                 deliveryLeaseGeneration);
        });
  }
};

class MyRideAutomationCharacteristicCallbacks
    : public NimBLECharacteristicCallbacks {
public:
  void onSubscribe(NimBLECharacteristic *, ble_gap_conn_desc *desc,
                   uint16_t subscriptions) override {
    recordSubscription(desc, kAutomationSubscription, subscriptions);
  }
  void onWrite(NimBLECharacteristic *pChar, ble_gap_conn_desc *desc) override {
    HostActivityScope activity("ride_automation");
    ScopedNimbleCallback callbackScope(desc);
    if (desc == nullptr) return;
    const Link source = callbackLink(desc->conn_handle);
    if (!source.connected || source.closing) return;
    if (shutdownWritesClosed.load()) return;
    const std::string frame = pChar->getValue();
    std::string payload;
    if (!decodeProtectedCommand(
            source, device_ownership::AuthenticatedChannel::RideAutomation, frame,
            payload, "ride automation characteristic") ||
        !requireAuthenticated("ride automation"))
      return;
    if (!admitRideAutomationFrame(
            reinterpret_cast<const uint8_t *>(payload.data()), payload.size()))
      Serial.println("BLE Ride Automation: rejected native frame");
  }
};

class MyScreenConfigurationCharacteristicCallbacks
    : public NimBLECharacteristicCallbacks {
public:
  void onSubscribe(NimBLECharacteristic *, ble_gap_conn_desc *desc,
                   uint16_t subscriptions) override {
    recordSubscription(desc, kScreenSubscription, subscriptions);
  }
  void onWrite(NimBLECharacteristic *pChar, ble_gap_conn_desc *desc) override {
    HostActivityScope activity("screen");
    ScopedNimbleCallback callbackScope(desc);
    if (desc == nullptr) return;
    const Link source = callbackLink(desc->conn_handle);
    if (!source.connected || source.closing) return;
    if (shutdownWritesClosed.load()) return;
    const std::string frame = pChar->getValue();
    std::string payload;
    if (!screen_configuration::isReady() ||
        !decodeProtectedCommand(
            source, device_ownership::AuthenticatedChannel::ScreenConfiguration,
            frame, payload, "screen configuration characteristic") ||
        !requireAuthenticated("screen configuration")) {
      return;
    }
    const auto *bytes =
        reinterpret_cast<const uint8_t *>(payload.data());
    uint32_t requestID = 0;
    if (screen_configuration_protocol::decodeRequest(
            bytes, payload.size(), requestID)) {
      if (screenConfigurationMutex == nullptr ||
          xSemaphoreTake(screenConfigurationMutex, 0) != pdTRUE) {
        return;
      }
      pendingScreenConfiguration.source = source.recipient();
      if (pendingScreenConfiguration.snapshotRequested ||
          screenConfigurationSnapshotActive.load(
              std::memory_order_acquire)) {
        pendingScreenConfiguration.acknowledgementReady = true;
        pendingScreenConfiguration.acknowledgementRequestID = requestID;
        pendingScreenConfiguration.acknowledgementResult =
            screen_configuration::CommitResult::Busy;
      } else {
        pendingScreenConfiguration.snapshotRequested = true;
        pendingScreenConfiguration.snapshotRequestID = requestID;
      }
      xSemaphoreGive(screenConfigurationMutex);
      ui_scheduler::notify(ui_scheduler::WakeReason::Ble);
      return;
    }
    // With SCREEN_ACTIVATION_ENABLED off, SCSW stays an ignored frame exactly
    // as it was before activation existed.
    screen_configuration_protocol::ActivationRequest activation{};
    const auto activationDecode =
        device_capabilities_protocol::SCREEN_ACTIVATION_ENABLED
            ? screen_configuration_protocol::decodeActivationRequest(
                  bytes, payload.size(), activation)
            : screen_configuration_protocol::ActivationDecode::NotActivation;
    if (activationDecode !=
        screen_configuration_protocol::ActivationDecode::NotActivation) {
      if (screenConfigurationMutex == nullptr ||
          xSemaphoreTake(screenConfigurationMutex, 0) != pdTRUE) {
        return;
      }
      const bool malformed =
          activationDecode ==
          screen_configuration_protocol::ActivationDecode::Malformed;
      pendingScreenConfiguration.source = source.recipient();
      if (malformed || pendingScreenConfiguration.activationRequested) {
        if (activation.requestID != 0) {
          pendingScreenConfiguration.activationRejectionReady = true;
          pendingScreenConfiguration.activationRejectedRequestID =
              activation.requestID;
          pendingScreenConfiguration.activationRejectedResult =
              malformed ? screen_configuration_protocol::
                              ScreenActivationResult::Malformed
                        : screen_configuration_protocol::
                              ScreenActivationResult::Busy;
        }
      } else {
        pendingScreenConfiguration.activationRequested = true;
        pendingScreenConfiguration.activation = activation;
      }
      xSemaphoreGive(screenConfigurationMutex);
      ui_scheduler::notify(ui_scheduler::WakeReason::Ble);
      return;
    }
    if (!screen_configuration_protocol::hasMagic(
            bytes, payload.size(),
            ride_ble_protocol_generated::SCREEN_CONFIGURATION_UPLOAD_MAGIC)) {
      return;
    }
    if (payload.size() >= 8)
      requestID = screen_configuration_protocol::readUInt32LE(bytes + 4);
    if (screenConfigurationMutex == nullptr ||
        xSemaphoreTake(screenConfigurationMutex, 0) != pdTRUE) {
      return;
    }
    pendingScreenConfiguration.source = source.recipient();
    const auto result = screenConfigurationUpload.consume(
        bytes, payload.size(), millis());
    if (result == screen_configuration_protocol::ChunkResult::Rejected) {
      if (requestID != 0) {
        pendingScreenConfiguration.acknowledgementReady = true;
        pendingScreenConfiguration.acknowledgementRequestID = requestID;
        pendingScreenConfiguration.acknowledgementResult =
            screen_configuration::CommitResult::Malformed;
      }
    } else if (result ==
               screen_configuration_protocol::ChunkResult::Complete) {
      if (pendingScreenConfiguration.uploadReady ||
          screenConfigurationSnapshotActive.load(std::memory_order_acquire)) {
        pendingScreenConfiguration.acknowledgementReady = true;
        pendingScreenConfiguration.acknowledgementRequestID =
            screenConfigurationUpload.requestID();
        pendingScreenConfiguration.acknowledgementResult =
            screen_configuration::CommitResult::Busy;
      } else {
        screenCommitPending.store(true);
        pendingScreenConfiguration.supportsMapDetails = supportsScreenMapDetails(source.clientVersion);
        pendingScreenConfiguration.music = {
            source.clientVersion >= device_capabilities_protocol::TWO_LINK_CLIENT_VERSION,
            music_bond::state() != music_bond::State::None};
        pendingScreenConfiguration.uploadReady = true;
        pendingScreenConfiguration.uploadRequestID =
            screenConfigurationUpload.requestID();
        pendingScreenConfiguration.baseRevision =
            screenConfigurationUpload.baseRevision();
        pendingScreenConfiguration.documentLength =
            screenConfigurationUpload.payloadLength();
        std::memcpy(pendingScreenConfiguration.document.data(),
                    screenConfigurationUpload.payload(),
                    pendingScreenConfiguration.documentLength);
      }
      screenConfigurationUpload.reset();
    }
    xSemaphoreGive(screenConfigurationMutex);
    ui_scheduler::notify(ui_scheduler::WakeReason::Ble);
  }
};

/**
 * @brief Settings characteristic callback - receives runtime config from iOS
 * app Format: [settingId:1][value:4] = 5 bytes Setting IDs: 1=minPolygonSize,
 * 2=detailLevel, 3=routeLineWidth, 9=streetLineWidth,
 * 10=positionMarkerScale
 */
class MySettingsCharacteristicCallbacks : public NimBLECharacteristicCallbacks {
public:
  void onWrite(NimBLECharacteristic *pChar, ble_gap_conn_desc *desc) override {
    HostActivityScope activity("settings");
    ScopedNimbleCallback callbackScope(desc);
    if (desc == nullptr) return;
    const Link source = callbackLink(desc->conn_handle);
    if (!source.connected || source.closing) return;
    if (shutdownWritesClosed.load()) return;
    const std::string frame = pChar->getValue();
    std::string value;
    bool scopedWatchSession = false;
    if (!decodeProtectedCommand(
            source, device_ownership::AuthenticatedChannel::Settings, frame, value,
            "settings characteristic", &scopedWatchSession)) {
      return;
    }

    if (handleFirmwareMaintenancePayload(
            value, mapTransferStatusCharacteristic, scopedWatchSession,
            "settings characteristic")) {
      return;
    }

    if (value.size() == ride_automation_protocol::FALLBACK_PREFIX_SIZE +
                            ride_automation_protocol::FRAME_SIZE &&
        std::memcmp(value.data(), ride_automation_protocol::FALLBACK_PREFIX,
                    ride_automation_protocol::FALLBACK_PREFIX_SIZE) == 0) {
      if (!admitRideAutomationFrame(
              reinterpret_cast<const uint8_t *>(value.data()) +
                  ride_automation_protocol::FALLBACK_PREFIX_SIZE,
              ride_automation_protocol::FRAME_SIZE))
        Serial.println("BLE Ride Automation: rejected fallback frame");
      return;
    }

    if (handleDestinationPickerPayload(value, "native destination picker")) {
      power_metrics::noteBlePacket(power_metrics::BlePacketClass::Control);
      return;
    }

    if (handleRendererDiagnosticsCommand(value,
                                         "native renderer diagnostics")) {
      return;
    }

    if (hasPrefix(value, "MTRN")) {
      power_metrics::noteBlePacket(power_metrics::BlePacketClass::Transfer);
      if (!requireAuthenticated("native map transfer control")) {
        return;
      }
      handleMapTransferControlPayload((const uint8_t *)value.data() + 4,
                                      value.length() - 4,
                                      mapTransferStatusCharacteristic);
      return;
    }

    if (hasPrefix(value, "MOPQ|")) {
      if (requireAuthenticated("map operation query"))
        mapTransferHttp.requestOperationStatus(value.substr(5));
      return;
    }

    if (hasPrefix(value, "MSTS")) {
      power_metrics::noteBlePacket(power_metrics::BlePacketClass::Transfer);
      if (!requireAuthenticated("native map transfer status")) {
        return;
      }
      queueTransferControl(ble_transfer::Action::None,
                           ble_transfer::NotifyMap);
      return;
    }

    if (hasPrefix(value, "DTRN")) {
      power_metrics::noteBlePacket(power_metrics::BlePacketClass::Transfer);
      if (!requireAuthenticated("native device transfer control")) {
        return;
      }
      handleGenericTransferControlPayload((const uint8_t *)value.data() + 4,
                                          value.length() - 4,
                                          mapTransferStatusCharacteristic);
      return;
    }

    if (handleDeviceCapabilitiesCommand(value,
                                        mapTransferStatusCharacteristic,
                                        "native device capabilities")) {
      power_metrics::noteBlePacket(power_metrics::BlePacketClass::Control);
      return;
    }

    if (hasPrefix(value, "DSTS")) {
      power_metrics::noteBlePacket(power_metrics::BlePacketClass::Transfer);
      if (!requireAuthenticated("native device transfer status")) {
        return;
      }
      queueTransferControl(ble_transfer::Action::None,
                           ble_transfer::NotifyGeneric);
      return;
    }

    if (handleSoundPlayCommand(value, "native sound playback", "native")) {
      power_metrics::noteBlePacket(power_metrics::BlePacketClass::Audio);
      return;
    }

    if (handlePowerButtonHonkCommand(value, "native PWR honk configuration",
                                     "native",
                                     mapTransferStatusCharacteristic)) {
      power_metrics::noteBlePacket(power_metrics::BlePacketClass::Audio);
      return;
    }

    if (!requireAuthenticated("map setting")) {
      power_metrics::noteBlePacket(power_metrics::BlePacketClass::Settings);
      return;
    }

    queueMapInput(source.recipient(), PendingMapInputType::Setting,
                  (const uint8_t *)value.data(), value.length(), "native");
  }
};

class MyAuthCharacteristicCallbacks : public NimBLECharacteristicCallbacks {
public:
  void onSubscribe(NimBLECharacteristic *, ble_gap_conn_desc *desc,
                   uint16_t subscriptions) override {
    recordSubscription(desc, kAuthSubscription, subscriptions);
  }
  void onWrite(NimBLECharacteristic *pChar, ble_gap_conn_desc *desc) override {
    HostActivityScope activity("auth");
    ScopedNimbleCallback callbackScope(desc);
    if (desc == nullptr) return;
    const Link source = callbackLink(desc->conn_handle);
    if (!source.connected || source.closing) return;
    if (shutdownWritesClosed.load()) return;
    std::string value = pChar->getValue();
    if (!value.empty()) {
      power_metrics::noteBlePacket(power_metrics::BlePacketClass::Auth);
      handleAuthPayload(source, value);
      ui_scheduler::notify(ui_scheduler::WakeReason::Ble);
    }
  }
};

// ============================================================================
// BLE Navigation Server Implementation
// ============================================================================

/**
 * @brief Load all map settings from NVS at startup
 */
static void loadSettingsFromNVS() {
  Preferences prefs;
  prefs.begin("mapSettings", false);

  map_profile_persistence::load(prefs, mapRenderSettings.mapStyle,
                                mapRenderSettings.mapNavigationStyle);
  mapRenderSettings.mapNavigationBirdsEyeEnabled =
      map_profile_persistence::loadBirdsEyeEnabled(prefs);
  mapRenderSettings.mapNavigationBirdsEyePerspective =
      map_profile_persistence::loadBirdsEyePerspective(prefs);
  mapRenderSettings.mapNavigation3DBuildingsEnabled =
      map_profile_persistence::load3DBuildingsEnabled(prefs);
  mapRenderSettings.mapRotationMode = prefs.getUChar("mapRotMode", 0);
  mapRenderSettings.mapNavigationRotationMode =
      map_profile_persistence::loadNavigationRotation(prefs);
  navigationBatterySaving.store(
      supportsNavigationMotion && prefs.getBool("navBattery", false));
  mapRenderSettings.mapTheme =
      map_visual_style::themeFromValue(prefs.getUChar("mapTheme", 0));
  mapRenderSettings.tapToSwitchScreens = prefs.getUChar("tapSwitch", 0);
  mapRenderSettings.friendMarkerScalePercent = social_riders::clampMarkerScale(
      prefs.getUShort("friendScale", social_riders::MIN_MARKER_SCALE));
  {
    const int32_t storedLocalTime = prefs.getInt("localTime", local_time::UNKNOWN);
    localTimeSetting.store(local_time::isValidSetting(storedLocalTime)
                               ? storedLocalTime
                               : local_time::UNKNOWN);
  }
  if (board_traits::epaper) {
    mapRenderSettings.mapNavigationBirdsEyeEnabled = 0;
    mapRenderSettings.mapNavigation3DBuildingsEnabled = 0;
    mapRenderSettings.mapRotationMode = 0;
    mapRenderSettings.mapNavigationRotationMode = 0;
    mapRenderSettings.tapToSwitchScreens = 0;
  }
  uint8_t storedScreenMask =
      prefs.getUChar("screenMask", DEVICE_SCREEN_DEFAULT_MASK);
  if (!prefs.getBool("batteryScrV1", false)) {
    storedScreenMask |= deviceScreenBit(DEVICE_SCREEN_BATTERY_STATUS);
    prefs.putUChar("screenMask", storedScreenMask);
    prefs.putBool("batteryScrV1", true);
  }
  mapRenderSettings.enabledScreensMask =
      normalizedEnabledScreensMask(storedScreenMask);
  mapRenderSettings.defaultScreen = normalizedDefaultScreen(
      prefs.getUChar("defaultScreen", DEVICE_SCREEN_MAP_PLUS_NAVIGATION),
      mapRenderSettings.enabledScreensMask);
  mapRenderSettings.disconnectedSleepTimeoutSeconds =
      disconnected_timeout_setting::load(prefs);
  const uint32_t storedVisibilityMask = prefs.getUInt("visMask", 0x3FF);
  mapRenderSettings.navigationOverlayVisibilityMask =
      storedVisibilityMask & MAP_VISIBILITY_OVERLAY_MASK;

  prefs.end();

  Serial.printf("BLE: Loaded settings from NVS - minPolySize=%d, "
                "detailLevel=%d, routeWidth=%d, streetWidth=%d, "
                "markerScale=%d, navBirdEye=%d, navBirdTilt=%d, tapSwitch=%d, "
                "screenMask=0x%02X, defaultScreen=%d, discSleepSec=%lu\n",
                mapRenderSettings.mapStyle.minPolygonSize,
                mapRenderSettings.mapStyle.detailLevel,
                mapRenderSettings.mapStyle.routeLineWidth,
                mapRenderSettings.mapStyle.streetLineWidth,
                mapRenderSettings.mapStyle.positionMarkerScale,
                mapRenderSettings.mapNavigationBirdsEyeEnabled ? 1 : 0,
                mapRenderSettings.mapNavigationBirdsEyePerspective,
                mapRenderSettings.tapToSwitchScreens,
                mapRenderSettings.enabledScreensMask,
                mapRenderSettings.defaultScreen,
                (unsigned long)
                    mapRenderSettings.disconnectedSleepTimeoutSeconds);
}

void BLENavigationServer::init(const char *deviceName) try {
  if (initialized) {
    Serial.println("BLE: Already initialized");
    return;
  }

  const bool maintenanceBoot = firmware_maintenance::active();
  bool screenConfigurationReady = false;
  if (!maintenanceBoot) {
    // Normal riding services own persisted render settings and their input
    // mailboxes. Maintenance deliberately avoids these allocations.
    loadSettingsFromNVS();

    screenConfigurationMutex = xSemaphoreCreateMutexStatic(
        &screenConfigurationMutexStorage);
    screenConfigurationReady =
        screenConfigurationMutex != nullptr &&
        screen_configuration::initialize(mapRenderSettings);
    if (!screenConfigurationReady) {
      Serial.println(
          "BLE screens: initialization failed; capability remains disabled");
    }

    if (!ensurePendingSettingInputs()) {
      Serial.println("BLE: failed to allocate map setting mailbox in PSRAM");
      // Settings are advertised by the normal navigation service. Do not bring
      // up a partially functional service that will authenticate successfully
      // and then reject every settings packet.
      return;
    }

    if (pendingMapInputMutex == nullptr) {
      pendingMapInputMutex = xSemaphoreCreateMutexStatic(
          &pendingMapInputMutexStorage);
      if (pendingMapInputMutex == nullptr) {
        Serial.println("BLE: failed to create serialized map input mailbox");
        return;
      }
    }
  }

  Serial.println("BLE: Initializing NimBLE server...");

  if (!maintenanceBoot && destinationCatalogReassemblerMutex == nullptr) {
    destinationCatalogReassemblerMutex = xSemaphoreCreateMutexStatic(
        &destinationCatalogReassemblerMutexStorage);
  }

  if (deviceOwnershipMutex == nullptr) {
    deviceOwnershipMutex =
        xSemaphoreCreateMutexStatic(&deviceOwnershipMutexStorage);
  }

  if (linkRegistryMutex == nullptr) {
    linkRegistryMutex = xSemaphoreCreateMutexStatic(&linkRegistryMutexStorage);
  }

  if (notificationTransportMutex == nullptr) {
    notificationTransportMutex =
        xSemaphoreCreateMutexStatic(&notificationTransportMutexStorage);
  }

  if (!maintenanceBoot && diagnosticsSessionMutex == nullptr) {
    diagnosticsSessionMutex =
        xSemaphoreCreateMutexStatic(&diagnosticsSessionMutexStorage);
  }

  std::string effectiveDeviceName = deviceName;
  std::string stableDeviceId;
  bool ownershipClaimed = true;
  bool ownershipStateValid = false;
  music_bond::Owner initialMusicOwner{};
  std::vector<uint8_t> manufacturerData;
  if (!deviceOwnershipMutex || !linkRegistryMutex || !notificationTransportMutex ||
      xSemaphoreTake(deviceOwnershipMutex, pdMS_TO_TICKS(250)) != pdTRUE)
    return;
  {
    struct ReleaseOwnership {
      ~ReleaseOwnership() { xSemaphoreGive(deviceOwnershipMutex); }
    } release;
    deviceOwnership.configureLeaseProtocol(
        BICINO_EXPLICIT_LEASE, !maintenanceBoot, ble_session_policy::kWatchReservationMs);
    deviceOwnership.setReceiptSink([](LinkKey key, const std::string &receipt) {
      notifyAuthResponse(lookupLink(key), receipt, true);
    });
    deviceOwnershipReady = deviceOwnership.begin();
    if (deviceOwnershipReady) {
      effectiveDeviceName = deviceOwnership.advertisedName();
      stableDeviceId = deviceOwnership.deviceIdHex();
      ownershipClaimed = deviceOwnership.isClaimed();
      ownershipStateValid = deviceOwnership.validOwnerState(initialMusicOwner);
      twoLinkAvailable.store(BICINO_TWO_LINK && ownershipClaimed &&
                             ownershipStateValid && !maintenanceBoot);
      watchRegistered.store(deviceOwnership.hasWatchController());
      manufacturerData = deviceOwnership.advertisementManufacturerData();
    }
    ownershipStateValidSnapshot.store(ownershipStateValid,
                                      std::memory_order_release);
    forgetMusicPending.store(false, std::memory_order_release);
    disableMusicPending.store(false, std::memory_order_release);
  }
  if (deviceOwnershipReady) {
    mapTransferHttp.setOperationDeviceID(stableDeviceId);
    firmwareUpdateHttp.setOperationDeviceID(stableDeviceId);
    Serial.printf("BLE: Ownership identity=%s claimed=%d name='%s'\n",
                  stableDeviceId.c_str(), ownershipClaimed,
                  effectiveDeviceName.c_str());
    if (!maintenanceBoot)
      queueOwnershipUiUpdate();
  } else {
    portENTER_CRITICAL(&ownershipUiMux);
    ownershipUiClaimed = true;
    ownershipUiConnected = false;
    ownershipUiAuthenticated = false;
    ownershipUiPairingActive = false;
    ownershipUiPairingConfirmedOnDevice = false;
    ownershipUiPairingCode = 0;
    ownershipUiPairingGeneration = 0;
    ownershipUiUpdatePending = true;
    portEXIT_CRITICAL(&ownershipUiMux);
    if (!maintenanceBoot)
      ui_scheduler::notify(ui_scheduler::WakeReason::Ble);
    Serial.println("BLE: Ownership storage unavailable; authentication locked");
  }

  initBleIdentityAndSecurity(effectiveDeviceName.c_str());
  if (!deferredNotificationEventReady.load(std::memory_order_acquire)) {
    ble_npl_event_init(&deferredNotificationEvent,
                       deferredNotificationEventHandler, nullptr);
    deferredNotificationEventPending.store(false, std::memory_order_release);
    deferredNotificationEventScheduled.store(false,
                                             std::memory_order_release);
    deferredNotificationEventReady.store(true, std::memory_order_release);
  }
  startHostHeartbeat();
  NimBLEDevice::setPower(configuredTxPowerLevel());
  NimBLEDevice::setMTU(512); // Increase MTU for route geometry

  // Create server
  pServer = NimBLEDevice::createServer();
  if (!pServer) return;
  pServer->advertiseOnDisconnect(false);
  ble_npl_event_init(&linkPolicyEvent, applyLinkPolicy, nullptr);
  music_bond::configure(callbackLink, acceptMediaProof, readValidatedMusicOwner,
                        maintenanceBoot, ownershipStateValid, initialMusicOwner);
  apple_media::configurePairRequest(requestMusicPairing);
  pServer->setCallbacks(new MyBLEServerCallbacks(this));

  // Create BikeComputer Navigation Service.
  NimBLEService *pService = pServer->createService(SERVICE_UUID);

  if (!pService) return;

  // Create Navigation Instruction Characteristic (UUID 2A6E)
  pNavCharacteristic = pService->createCharacteristic(
      NAV_CHAR_UUID,
      NIMBLE_PROPERTY::WRITE | NIMBLE_PROPERTY::WRITE_NR |
          NIMBLE_PROPERTY::NOTIFY // Added NOTIFY support just in case
  );
  if (!pNavCharacteristic) return;
  mapTransferStatusCharacteristic = pNavCharacteristic;
  pNavCharacteristic->setCallbacks(new MyNavCharacteristicCallbacks());

  // Create local auth characteristic required by the current iOS app before it
  // marks the device as navigation-ready.
  pAuthCharacteristic = pService->createCharacteristic(
      AUTH_CHAR_UUID,
      NIMBLE_PROPERTY::WRITE | NIMBLE_PROPERTY::WRITE_NR |
          NIMBLE_PROPERTY::NOTIFY);
  if (!pAuthCharacteristic) return;
  pAuthCharacteristic->setCallbacks(new MyAuthCharacteristicCallbacks());
  pAuthCharacteristic->setValue("LOCKED");
  authCharacteristic = pAuthCharacteristic;

  // Preserve the normal GATT handle prefix through Settings during maintenance.
  // CoreBluetooth can retain the previously discovered handles across the
  // intentional reboot; changing their order would silently route native
  // transfer commands to the wrong characteristic.
  pRouteCharacteristic = pService->createCharacteristic(
      ROUTE_CHAR_UUID,
      NIMBLE_PROPERTY::WRITE | NIMBLE_PROPERTY::WRITE_NR |
          NIMBLE_PROPERTY::NOTIFY);
  if (!pRouteCharacteristic) return;
  if (maintenanceBoot) {
    pRouteCharacteristic->setCallbacks(
        new MyMaintenanceRejectedCharacteristicCallbacks());
  } else {
    pRouteCharacteristic->setCallbacks(new MyRouteCharacteristicCallbacks());
  }

  // Create GPS Position Characteristic (UUID 2A72)
  NimBLECharacteristic *pGPSCharacteristic = pService->createCharacteristic(
      GPS_CHAR_UUID, NIMBLE_PROPERTY::WRITE | NIMBLE_PROPERTY::WRITE_NR);
  if (!pGPSCharacteristic) return;
  if (maintenanceBoot) {
    pGPSCharacteristic->setCallbacks(
        new MyMaintenanceRejectedCharacteristicCallbacks());
  } else {
    pGPSCharacteristic->setCallbacks(new MyGPSCharacteristicCallbacks());
  }

  // Keep Settings active in maintenance for owner-authenticated transfer
  // control. Its callback rejects all normal riding/settings payloads while
  // maintenance is active.
  NimBLECharacteristic *pSettingsCharacteristic =
      pService->createCharacteristic(
          SETTINGS_CHAR_UUID,
          NIMBLE_PROPERTY::WRITE | NIMBLE_PROPERTY::WRITE_NR);
  if (!pSettingsCharacteristic) return;
  pSettingsCharacteristic->setCallbacks(new MySettingsCharacteristicCallbacks());

  if (!maintenanceBoot) {
    // Workout frames are accepted only after the same local authentication
    // handshake as navigation traffic and remain in RAM-only telemetry state.
    pWorkoutTelemetryCharacteristic = pService->createCharacteristic(
        WORKOUT_TELEMETRY_CHAR_UUID,
        NIMBLE_PROPERTY::WRITE | NIMBLE_PROPERTY::WRITE_NR);
    if (!pWorkoutTelemetryCharacteristic) return;
    pWorkoutTelemetryCharacteristic->setCallbacks(
        new MyWorkoutTelemetryCharacteristicCallbacks());

    pRideAutomationCharacteristic = pService->createCharacteristic(
        RIDE_AUTOMATION_CHAR_UUID,
        NIMBLE_PROPERTY::WRITE | NIMBLE_PROPERTY::WRITE_NR |
            NIMBLE_PROPERTY::NOTIFY);
    if (!pRideAutomationCharacteristic) return;
    pRideAutomationCharacteristic->setCallbacks(
        new MyRideAutomationCharacteristicCallbacks());

    if (screenConfigurationReady) {
      pScreenConfigurationCharacteristic = pService->createCharacteristic(
          SCREEN_CONFIGURATION_CHAR_UUID,
          NIMBLE_PROPERTY::WRITE | NIMBLE_PROPERTY::NOTIFY);
      if (!pScreenConfigurationCharacteristic) return;
      pScreenConfigurationCharacteristic->setCallbacks(
          new MyScreenConfigurationCharacteristicCallbacks());
      screenConfigurationCharacteristic = pScreenConfigurationCharacteristic;
    }
  }

  // Start service
  if (!pService->start()) return;

  // Start advertising
  NimBLEAdvertising *pAdvertising = NimBLEDevice::getAdvertising();
  if (!pAdvertising) return;
  pAdvertising->addServiceUUID(SERVICE_UUID);
  if (deviceOwnershipReady) {
    pAdvertising->setName(effectiveDeviceName);
    pAdvertising->setManufacturerData(manufacturerData);
  }
  pAdvertising->setScanResponse(true);
#if BLE_RADIO_CHARACTERIZATION
  applyCharacterizationAdvertisingMode(
      ble_radio_policy::AdvertisingMode::Fast, false);
#endif
  if constexpr (screen_configuration_protocol::MUSIC_SCREEN_ENABLED) {
    // A phone bonded for Music keeps this table between connections. Register
    // it now, ahead of the advertising start that would otherwise do so, and
    // queue Service Changed if it is not the table of the previous boot.
    pServer->start();
    apple_media::announceGattTableChange();
  }
  if (!pAdvertising->start()) return;

  initialized = true;
  bleDebugStats.update([this](BLEDebugStats &stats) {
    stats.initialized = true;
    stats.connected = connected;
    stats.authenticated = bleSessionAuthenticated;
  });
  Serial.printf("BLE: Server started, advertising as '%s'\n",
                effectiveDeviceName.c_str());
} catch (const std::bad_alloc &) {
  // The caller restarts through boot recovery. Never retry a partial GATT
  // registration in place or confirm a pending OTA image.
  initialized = false;
  Serial.println("BLE: startup allocation failed");
}

static void superviseLinks(bool stateRead, bool pairing) {
  bool needed = false;
  withLinkRegistry(0, [&](Registry &r) {
    const uint32_t now = millis();
    for (const auto &slot : r.slots()) {
      if (!slot.connected) continue;
      if (slot.closing) {
        needed |= static_cast<int32_t>(now - slot.closeAt) >= 0;
        continue;
      }
      if (!stateRead || slot.signedIn() || slot.media) continue;
      if (!ble_connection_policy::unauthenticatedDeadlinePassed(
              now, slot.windowStartMs, pairing && !twoLinkAvailable.load())) continue;
      r.update(slot, [&](Link &s) {
        s.closing = true;
        s.closeAt = now;
        s.localCause = static_cast<uint8_t>(
            ble_disconnect_diagnostics::LocalCause::UnauthenticatedDeadline);
      });
      needed = true;
    }
  });
  auto started = fastRecoveryStartedMs.load();
  if (started && static_cast<int32_t>(millis() - started) >=
          static_cast<int32_t>(ble_session_policy::kFastRecoveryMs) &&
      fastRecoveryStartedMs.compare_exchange_strong(started, 0))
    advertisingChanged.store(true);
  if (needed || advertisingChanged.load() || pairingWindowOpen.load())
    scheduleLinkPolicy();
}


// BEGIN shutdown reply quiescence
// (compiled on the host by tools/tests/test_ride_acknowledgement_fence.py)
//
// Bounded wait for outbound BLE replies during Stage::Drain. Exceeds
// kRideAcknowledgementWaitMs (1000 ms) so a pending ride ACK gets its full
// retry window plus NimBLE notification drain, while staying well inside the
// 5000 ms Stage::Drain barrier so a stalled peer cannot defer deep sleep.
static constexpr uint32_t kShutdownBleReplyDrainTimeoutMs = 2000;
static bool shutdownReplyDrainTimingStarted = false;
static uint32_t shutdownReplyDrainStartedMs = 0;

static bool hasPendingRideAcknowledgement() {
  portENTER_CRITICAL(&pendingRideAcknowledgementMux);
  const bool pending = pendingRideAcknowledgement.pending;
  portEXIT_CRITICAL(&pendingRideAcknowledgementMux);
  return pending;
}

static void clearPendingRideAcknowledgement() {
  portENTER_CRITICAL(&pendingRideAcknowledgementMux);
  pendingRideAcknowledgement.pending = false;
  portEXIT_CRITICAL(&pendingRideAcknowledgementMux);
}

static void clearDeferredNotificationQueue() {
  portENTER_CRITICAL(&deferredNotificationMux);
  notificationQueues.discardPending();
  portEXIT_CRITICAL(&deferredNotificationMux);
  deferredNotificationEventPending.store(false, std::memory_order_release);
}

static void beginShutdownBleReplyDrain() {
  shutdownReplyDrainTimingStarted = false;
  shutdownReplyDrainStartedMs = 0;
}

static bool pollShutdownBleReplyQuiescence(bool writesQuiescent) {
  if (!writesQuiescent) {
    if (deferredNotificationDepth() > 0) {
      deferredNotificationEventPending.store(true, std::memory_order_release);
    }
    scheduleDeferredNotificationEvent();
    return false;
  }
  const uint32_t nowMs = millis();
  if (!shutdownReplyDrainTimingStarted) {
    shutdownReplyDrainTimingStarted = true;
    shutdownReplyDrainStartedMs = nowMs;
  }
  const bool drainTimedOut =
      static_cast<uint32_t>(nowMs - shutdownReplyDrainStartedMs) >=
      kShutdownBleReplyDrainTimeoutMs;
  if (drainTimedOut) {
    // Never schedule another host drain after expiry. Retire the queue only
    // after the host has released its last event.
    if (deferredNotificationEventScheduled.load(std::memory_order_acquire))
      return false;
    clearPendingRideAcknowledgement();
    screenActivationResultPending = false;
    screenConfigurationAckPending = false;
    clearDeferredNotificationQueue();
    return true;
  }
  const bool peerConnected =
      bleNavServer.isConnected();
  if (!peerConnected) {
    clearPendingRideAcknowledgement();
    screenActivationResultPending = false;
    screenConfigurationAckPending = false;
    // Wait for any in-flight host drain to finish without scheduling another,
    // then retire queued frames for the disconnected link.
    if (deferredNotificationEventScheduled.load(std::memory_order_acquire)) {
      return false;
    }
    clearDeferredNotificationQueue();
    return true;
  }
  const bool peerAuthenticated =
      bleSessionAuthenticated.load(std::memory_order_acquire);
  if (!peerAuthenticated) {
    clearPendingRideAcknowledgement();
    screenActivationResultPending = false;
    screenConfigurationAckPending = false;
  } else {
    if (screenConfigurationResetRequested.exchange(
            false, std::memory_order_acq_rel)) {
      screenActivationResultPending = false;
      screenConfigurationAckPending = false;
    }
    pumpScreenConfigurationControlReplies();
    resendPendingRideAcknowledgement();
  }
  if (deferredNotificationDepth() > 0) {
    deferredNotificationEventPending.store(true, std::memory_order_release);
  }
  scheduleDeferredNotificationEvent();

  const bool rideAckPending = hasPendingRideAcknowledgement();
  const bool screenReplyPending =
      screenActivationResultPending || screenConfigurationAckPending;
  const uint8_t queuedNotifications = deferredNotificationDepth();
  const bool eventScheduled =
      deferredNotificationEventScheduled.load(std::memory_order_acquire);
  if (!rideAckPending && !screenReplyPending && queuedNotifications == 0 &&
      !eventScheduled) {
    return true;
  }
  return false;
}
// END shutdown reply quiescence

bool BLENavigationServer::pollShutdownQuiescence() {
  bool closedNow = false;
  bool linkQuiescent = false;
  portENTER_CRITICAL(&idleAdmissionMux);
  closedNow = !shutdownWritesClosed.exchange(true, std::memory_order_acq_rel);
  idleShutdownLink.closeAdmission();
  linkQuiescent = idleShutdownLink.quiescent();
  portEXIT_CRITICAL(&idleAdmissionMux);
  if (closedNow) {
    cancelDiagnosticsSessionStart();
    beginShutdownBleReplyDrain();
  }
  // Preparation can still own storage work after the BLE callback returned.
  // Drain its result and lease before storage shutdown may advance.
  processCompletedDiagnosticsSessionStart();
  const bool writesQuiescent =
      shutdownWritesInFlight.load(std::memory_order_acquire) == 0 &&
      linkQuiescent;
  const bool diagnosticsQuiescent =
      !diagnosticsSessionStartInProgress.load(std::memory_order_acquire);
  const bool repliesQuiescent =
      pollShutdownBleReplyQuiescence(writesQuiescent);
  return writesQuiescent && diagnosticsQuiescent && repliesQuiescent;
}

void BLENavigationServer::process() {
// BEGIN ble process shutdown guard
  processCompletedDiagnosticsSessionStart();
  drainProbeRecords();
  if (shutdownWritesClosed.load(std::memory_order_acquire)) {
    return;
  }
  scheduleDeferredNotificationEvent();
  // Maintenance boots need a reachable owner too, so this precedes them.
  superviseAdvertising(connected);
  resendPendingRideAcknowledgement();
// END ble process shutdown guard
  // The unauthenticated deadline uses the pairing state read under the
  // ownership lock, never the snapshot another task may have just cleared: a
  // registration clears the pairing and restarts the window together. A busy
  // lock defers the check to the next pass; without a lock it runs as before.
  // The window start is loaded before the clock is read, so a restart stored
  // in between is never measured against an earlier `now`.
  bool deadlineStateRead = !deviceOwnershipReady || deviceOwnershipMutex == nullptr;
  bool deadlinePairingActive = false;
  if (deviceOwnershipReady) {
    bool pairingExpired = false;
    auto expiredWriter = WriterChange::None;
    if (deviceOwnershipMutex != nullptr &&
        xSemaphoreTake(deviceOwnershipMutex, 0) == pdTRUE) {
      const bool wasPairing = deviceOwnership.hasPairingCode();
      deviceOwnership.process(millis());
      expiredWriter = publishWriterLocked(millis());
      ownershipPairingActiveSnapshot = deviceOwnership.hasPairingCode();
      pairingExpired = wasPairing && !ownershipPairingActiveSnapshot;
      deadlinePairingActive = ownershipPairingActiveSnapshot;
      deadlineStateRead = true;
      xSemaphoreGive(deviceOwnershipMutex);
    }
    writerChanged(expiredWriter);
    if (pairingExpired) {
      queueOwnershipUiUpdate();
    }
  }
  if (firmware_maintenance::active()) {
    // Maintenance boot deliberately has no renderer, waiting screen, map
    // input owner, destination picker, or screen-configuration runtime. Keep
    // only owner authentication, transfer control/status, notification
    // draining, and the unauthenticated-client deadline alive.
    processPendingTransferControl();
    pumpPendingDeviceTransferStatusChunks();
    scheduleDeferredNotificationEvent();
    superviseLinks(deadlineStateRead, deadlinePairingActive);
    return;
  }
  // A storage failure deliberately queues a fail-closed claimed snapshot even
  // though ownership processing itself is disabled. Apply it on the UI task so
  // a locked device never advertises the add-device Welcome experience.
  applyPendingOwnershipUiUpdate();
  // NimBLE callbacks run on the host task. Apply ownership presentation first
  // so a PAIRED/auth result queued in the same interval unblocks the first
  // post-pairing GPS fix or one-shot route. Then apply the latest
  // renderer-visible route, GPS, and per-setting state on the UI task so a
  // synchronous rolling build sees one stable generation throughout.
  processPendingMapInputs();
  processPendingScreenConfiguration();
  if (ownershipRestartRequested &&
      ownership_disconnect_policy::restartDue(millis(),
                                              ownershipRestartRequestedMs)) {
    Serial.println("BLE: Restarting after ownership removal");
    Serial.flush();
    power.deviceRestart();
  }
  processPendingTransferControl();
  if (mapTransferHttp.takeOperationStatusNotification())
    queueTransferControl(ble_transfer::Action::None, ble_transfer::NotifyMap);
  serviceMapStorageWork();
  pumpPendingMapSessionReady();
  if (!mapSessionStartHoldsStatus())
    pumpPendingMapTransferStatusChunks();
  if (!mapSessionStartHoldsStatus() &&
      pendingMapAvailabilityStatus.load(std::memory_order_acquire) &&
      !pendingMapTransferStatusChunks.active() && bleSessionAuthenticated &&
      ownerLink().signedIn() &&
      mapTransferStatusCharacteristic != nullptr &&
      pendingMapAvailabilityStatus.exchange(false,
                                            std::memory_order_acq_rel)) {
    requestMapStatus();
  }
  pumpPendingDeviceTransferStatusChunks();
  pumpPendingRendererDiagnosticsChunks();
  scheduleDeferredNotificationEvent();
  const uint32_t nowMs = millis();
#if BLE_RADIO_CHARACTERIZATION
  processRadioCharacterization(nowMs, pServer);
#endif
#if FIRMWARE_DIAGNOSTICS || POWER_METRICS
  constexpr uint32_t kConnectionParameterSamplePeriodMs = 5000;
  const uint32_t lastSampleMs =
      lastConnectionParameterSampleMs.load(std::memory_order_acquire);
  const uint16_t connectionHandle =
      representativeLink().handle;
  if (connectionHandle != BLE_HS_CONN_HANDLE_NONE &&
      nowMs - lastSampleMs >= kConnectionParameterSamplePeriodMs) {
    ble_gap_conn_desc description{};
    if (ble_gap_conn_find(connectionHandle, &description) == 0) {
      recordConnectionParameters(description, nowMs);
    } else {
      lastConnectionParameterSampleMs.store(nowMs, std::memory_order_release);
    }
  }
#endif
  if (destinationCatalogReassemblerMutex != nullptr &&
      xSemaphoreTake(destinationCatalogReassemblerMutex, 0) == pdTRUE) {
    const bool expired = destinationCatalogReassembler.expire(nowMs);
    xSemaphoreGive(destinationCatalogReassemblerMutex);
    if (expired) {
      Serial.println(
          "BLE Destination: discarded incomplete catalog after timeout");
    }
  }
  if (destinationRequestTimedOut(nowMs)) {
    const DestinationPickerStatusSnapshot status =
        getDestinationPickerStatusSnapshot();
    setDestinationPickerStatus(DestinationPickerStatusCode::Failed,
                               status.generation, status.token,
                               i18n::Text::NavigationOpenApp);
  } else if (destinationStatusShouldExpire(nowMs)) {
    const DestinationPickerStatusSnapshot status =
        getDestinationPickerStatusSnapshot();
    setDestinationPickerStatus(DestinationPickerStatusCode::Idle,
                               status.generation, status.token,
                               i18n::Text::NavigationStarting);
  }

  static uint32_t lastLog = 0;
  if (deviceOwnershipReady && deviceOwnershipMutex != nullptr &&
      xSemaphoreTake(deviceOwnershipMutex, 0) == pdTRUE) {
    ownershipPairingActiveSnapshot = deviceOwnership.hasPairingCode();
    deadlinePairingActive = ownershipPairingActiveSnapshot;
    deadlineStateRead = true;
    xSemaphoreGive(deviceOwnershipMutex);
  }
  {
    const uint32_t graceElapsedMs =
        deviceTransferHttp.bleLinkGraceElapsedMs(millis());
    if (deviceTransferHttp.expireBleLinkGraceIfDue(millis())) {
      recordTransferLinkGrace("expired", graceElapsedMs);
      queueTransferControl(ble_transfer::Action::DisableOnBleDisconnect,
                           ble_transfer::NotifyNone);
    }
  }
  syncTransferConnectionProfile();
  superviseLinks(deadlineStateRead, deadlinePairingActive);

#if FIRMWARE_DIAGNOSTICS
  if (millis() - lastLog > 5000) {
    lastLog = millis();
    bleDebugStats.update([this](BLEDebugStats &stats) {
      stats.initialized = initialized;
      stats.connected = connected;
      stats.authenticated = bleSessionAuthenticated;
    });

    if (connected) {
      Serial.println("BLE Status: CONNECTED");
    } else {
      // Only log advertising status if NOT connected, to confirm it's still
      // alive
      if (initialized)
        Serial.println("BLE Status: ADVERTISING (Waiting for connection...)");
    }

    const device_ownership::CryptoResourceDiagnostics cryptoResources =
        device_ownership::cryptoResourceDiagnostics();
    const BLEDebugStats logStats = bleDebugStats.read();
    Serial.printf("BLE Debug: up=%lus init=%d conn=%d auth=%d connects=%lu "
                  "disconnects=%lu authOK=%lu nav=%lu route=%lu gps=%lu "
                  "settings=%lu rejectAuth=%lu lastMs[c=%lu a=%lu n=%lu r=%lu "
                  "g=%lu s=%lu rej=%lu] gpsGapMs[last=%lu max=%lu] "
                  "cryptoDma[free=%lu largest=%lu minFree=%lu minLargest=%lu "
                  "rejected=%lu failed=%lu]\n",
                  millis() / 1000, initialized.load(), connected.load(),
                  bleSessionAuthenticated.load(), logStats.connectCount,
                  logStats.disconnectCount, logStats.authSuccessCount,
                  logStats.navPacketCount, logStats.routePacketCount,
                  logStats.gpsPacketCount,
                  logStats.settingsPacketCount,
                  logStats.rejectedUnauthenticatedCount,
                  logStats.lastConnectMs, logStats.lastAuthSuccessMs,
                  logStats.lastNavPacketMs,
                  logStats.lastRoutePacketMs,
                  logStats.lastGpsPacketMs,
                  logStats.lastSettingsPacketMs,
                  logStats.lastRejectedUnauthenticatedMs,
                  logStats.lastGpsPacketGapMs,
                  logStats.maximumGpsPacketGapMs,
                  static_cast<unsigned long>(cryptoResources.current.dmaFree),
                  static_cast<unsigned long>(
                      cryptoResources.current.dmaLargest),
                  static_cast<unsigned long>(cryptoResources.minimumDmaFree),
                  static_cast<unsigned long>(
                      cryptoResources.minimumDmaLargest),
                  static_cast<unsigned long>(
                      cryptoResources.headroomRejections),
                  static_cast<unsigned long>(
                      cryptoResources.operationFailures));
  }
#else
  (void)lastLog;
#endif
}

void BLENavigationServer::noteMapAvailabilityChanged() {
  pendingMapAvailabilityStatus.store(true, std::memory_order_release);
}

void BLENavigationServer::requestDeviceTransferStatusNotification() {
  queueTransferControl(ble_transfer::Action::None,
                       ble_transfer::NotifyGeneric);
}

void BLENavigationServer::noteUserWake() {
#if BLE_RADIO_CHARACTERIZATION
  radioUserWakePending.store(true, std::memory_order_release);
#endif
}

void BLENavigationServer::setNavigationActivity(bool active) {
#if BLE_RADIO_CHARACTERIZATION
  radioNavigationActive.store(active, std::memory_order_release);
#else
  (void)active;
#endif
}

void BLENavigationServer::syncTransferConnectionProfile() {
  const bool sessionEnabled = deviceTransferHttp.isSessionEnabled();
  observeTransferWindow(sessionEnabled);
#if !BLE_RADIO_CHARACTERIZATION
  using ble_radio_policy::ConnectionProfile;
  // Only the update task changes the requests. Each physical link starts
  // independently, even if NimBLE recycled its predecessor's handle.
  struct Request {
    LinkKey key{};
    ConnectionProfile profile = ConnectionProfile::Unset;
  };
  static std::array<Request, ble_link_snapshot::kMaxLinks> requests{};
  if (pServer == nullptr || !connected) return;
  Registry::Slots links{};
  withLinkRegistry(portMAX_DELAY, [&](Registry &r) { links = r.slots(); });
  const bool workout = workout_telemetry_runtime::isCurrentWorkoutActive();
  for (const Link &link : links) {
    if (!link.connected || link.closing || !link.signedIn()) continue;
    Request &request = requests[link.slot];
    if (request.key != link) request = {link, ConnectionProfile::Unset};
    const auto next = ble_radio_policy::nextLinkProfile(
        request.profile, link.signedIn(),
        sessionEnabled && link.role == LinkRole::Owner, workout && link.writer);
    if (next == request.profile) continue;
    const auto current = lookupLink(link);
    if (!current.owns(link.recipient()) || current.writer != link.writer ||
        current.role != link.role) continue;
    const auto &params = ble_radio_policy::connectionParameters(next);
    pServer->updateConnParams(link.handle, params.minimumIntervalUnits,
                              params.maximumIntervalUnits, params.latency,
                              params.supervisionTimeoutUnits);
    request.profile = next;
    // Records the request, not acceptance by the central.
    (void)ride_diagnostics::record(
        ride_diagnostics::Level::Info, "ble", "connection_profile",
        next == ConnectionProfile::Transfer ? "{\"state\":\"transfer\"}"
        : link.role == LinkRole::Watch ? "{\"state\":\"navigation\",\"role\":\"watch\"}"
                                      : "{\"state\":\"navigation\",\"role\":\"owner\"}");
  }
#endif
}

bool BLENavigationServer::routeElevationSessionActive() const {
  return route_elevation_config::ENABLED && connected && bleSessionAuthenticated &&
         bleSessionSupportsRouteElevation.load(std::memory_order_acquire);
}

bool BLENavigationServer::canRequestWorldRadio() const {
#if !defined(FIRMWARE_DIAGNOSTICS) || !FIRMWARE_DIAGNOSTICS
  return false;
#else
  return world_radio_config::ENABLED && connected && bleSessionAuthenticated &&
         pNavCharacteristic != nullptr &&
         bleSessionSupportsWorldRadio.load(std::memory_order_acquire);
#endif
}

bool BLENavigationServer::requestWorldRadio(
    const world_radio_protocol::Request &request) {
  if (!canRequestWorldRadio()) {
    return false;
  }
  uint8_t payload[world_radio_protocol::REQUEST_BYTES]{};
  if (!world_radio_protocol::encodeRequest(request, payload, sizeof(payload))) {
    return false;
  }
  return notifyAuthenticatedNavigation(pNavCharacteristic, payload,
                                       sizeof(payload));
}

BLEDebugStats BLENavigationServer::getDebugStats() const {
  BLEDebugStats stats = bleDebugStats.read();
  stats.initialized = initialized;
  stats.connected = connected;
  stats.authenticated = bleSessionAuthenticated;
  portENTER_CRITICAL(&radioDebugMux);
  stats.connectionParametersValid =
      radioDebugSnapshot.connectionParametersValid;
  stats.connectionIntervalUnits = radioDebugSnapshot.connectionIntervalUnits;
  stats.connectionLatency = radioDebugSnapshot.connectionLatency;
  stats.supervisionTimeoutUnits =
      radioDebugSnapshot.supervisionTimeoutUnits;
  stats.connectionParameterSampleCount =
      radioDebugSnapshot.connectionParameterSampleCount;
  stats.lastConnectionParameterSampleMs =
      radioDebugSnapshot.lastConnectionParameterSampleMs;
  stats.advertisingMode = radioDebugSnapshot.advertisingMode;
  stats.requestedConnectionProfile =
      radioDebugSnapshot.requestedConnectionProfile;
  portEXIT_CRITICAL(&radioDebugMux);
  return stats;
}

bool BLENavigationServer::hasRideWriter() const {
  return writerLink().signedIn();
}

bool BLENavigationServer::isAuthenticated() const {
  return bleSessionAuthenticated.load(std::memory_order_acquire);
}

bool BLENavigationServer::supportsExplicitInvalidGpsHeading() const {
  const auto writer = writerLink();
  return (writer.signedIn() ? writer : ownerLink()).clientVersion >=
      device_capabilities_protocol::EXPLICIT_INVALID_GPS_HEADING_CLIENT_VERSION;
}

bool BLENavigationServer::takeRendererBenchmarkWindowRequest(
    renderer_diagnostics_ble_protocol::WindowRequest &request) {
  bool available = false;
  portENTER_CRITICAL(&rendererWindowRequestMux);
  if (rendererWindowRequestPending) {
    request = pendingRendererWindowRequest;
    pendingRendererWindowRequest = {};
    rendererWindowRequestPending = false;
    available = true;
  }
  portEXIT_CRITICAL(&rendererWindowRequestMux);
  return available && bleSessionAuthenticated &&
         bleSessionSupportsRendererDiagnostics.load(std::memory_order_acquire);
}

bool BLENavigationServer::forgetOwner() {
  bool cleared = false;
  bool invalidated = false;
  if (deviceOwnershipReady && deviceOwnershipMutex != nullptr &&
      xSemaphoreTake(deviceOwnershipMutex, pdMS_TO_TICKS(250)) == pdTRUE) {
    const bool wasClaimed = deviceOwnership.isClaimed();
    device_ownership::OwnerId beforeOwner{};
    const bool wasValid = deviceOwnership.validOwnerState(beforeOwner);
    cleared = wasClaimed && deviceOwnership.clearOwner();
    device_ownership::OwnerId afterOwner{};
    const bool isValidAfter = deviceOwnership.validOwnerState(afterOwner);
    invalidated = wasClaimed && !cleared && wasValid && !isValidAfter;
    if (cleared || invalidated) {
      const uint32_t now = millis();
      publishSessionsLocked(now, cleared);
      publishWriterLocked(now);
      if (cleared) {
        forgetMusicPending.store(true, std::memory_order_release);
      } else {
        disableMusicPending.store(true, std::memory_order_release);
      }
    }
    xSemaphoreGive(deviceOwnershipMutex);
  }
  if (!cleared && !invalidated) {
    return false;
  }
  scheduleLinkPolicy();
  writerChanged(WriterChange::Session);
  resetOwnerCapabilities();
  // Physical owner recovery is an immediate authorization boundary. Revoke
  // the token before the scheduled restart rather than relying on that later
  // restart to eventually tear the session down.
  stopActiveDeviceTransfer();
  ownershipAdvertisingDirty = true;
  queueOwnershipUiUpdate();
  if (!cleared) {
    Serial.println("BLE: Physical owner clear failed after invalidation; locked");
    return false;
  }
  ownershipRestartRequestedMs.store(millis());
  ownershipRestartRequested.store(true);
  Serial.println("BLE: Owner cleared by physical recovery action");
  return true;
}

bool BLENavigationServer::cancelOwnershipPairing() {
  if (!deviceOwnershipReady || !deviceOwnershipMutex ||
      xSemaphoreTake(deviceOwnershipMutex, pdMS_TO_TICKS(50)) != pdTRUE)
    return false;
  const bool cancelled = deviceOwnership.cancelPairingOnDevice();
  xSemaphoreGive(deviceOwnershipMutex);
  if (cancelled) queueOwnershipUiUpdate();
  return cancelled;
}

void BLENavigationServer::noteOwnershipDisplayGenerationCompleted(uint32_t generation) {
  portENTER_CRITICAL(&ownershipUiMux);
  ownershipComparisonRenderGate.displayGenerationCompleted(generation);
  portEXIT_CRITICAL(&ownershipUiMux);
}

void BLENavigationServer::noteOwnershipDisplayFlushCompleted() {
  portENTER_CRITICAL(&ownershipUiMux);
  ownershipComparisonRenderGate.displayFlushed();
  portEXIT_CRITICAL(&ownershipUiMux);
}

bool BLENavigationServer::ownershipPairingRenderedRequest(
    uint32_t &pairingGeneration) {
  portENTER_CRITICAL(&ownershipUiMux);
  pairingGeneration = ownershipComparisonRenderGate.renderedGeneration();
  portEXIT_CRITICAL(&ownershipUiMux);
  return pairingGeneration != 0;
}

bool BLENavigationServer::armOwnershipPairingConfirmation(
    uint32_t pairingGeneration) {
  portENTER_CRITICAL(&ownershipUiMux);
  const bool requestMatches = pairingGeneration != 0 &&
      ownershipComparisonRenderGate.renderedGeneration() ==
          pairingGeneration;
  portEXIT_CRITICAL(&ownershipUiMux);
  if (!requestMatches || !deviceOwnershipReady ||
      deviceOwnershipMutex == nullptr ||
      xSemaphoreTake(deviceOwnershipMutex, pdMS_TO_TICKS(250)) != pdTRUE) {
    return false;
  }
  const bool armed =
      deviceOwnership.armPairingConfirmation(pairingGeneration);
  xSemaphoreGive(deviceOwnershipMutex);
  portENTER_CRITICAL(&ownershipUiMux);
  ownershipComparisonRenderGate.consumeRendered(pairingGeneration);
  portEXIT_CRITICAL(&ownershipUiMux);
  return armed;
}

static bool hasPendingScreenConfigurationInput() {
  if (!screen_configuration::isReady() || !screenConfigurationMutex)
    return false;
  if (xSemaphoreTake(screenConfigurationMutex, 0) != pdTRUE) return true;
  // A staged edit still needs to run even when a preceding reply is blocked.
  const bool pending = pendingScreenConfiguration.activationRequested ||
      pendingScreenConfiguration.activationRejectionReady ||
      pendingScreenConfiguration.uploadReady ||
      pendingScreenConfiguration.acknowledgementReady ||
      (pendingScreenConfiguration.snapshotRequested &&
       !screenConfigurationSnapshotActive.load(std::memory_order_acquire));
  xSemaphoreGive(screenConfigurationMutex);
  return pending;
}

static bool hasPendingInboundBleInput() {
  return pendingMapInputCount.load(std::memory_order_acquire) != 0 ||
         !pendingTransferControl.empty() || mapStorageWork.entering() ||
         hasPendingScreenConfigurationInput() ||
         diagnosticsSessionPreparationComplete.load(std::memory_order_acquire);
}

disconnected_shutdown_policy::Observation
BLENavigationServer::drainPendingInputsForShutdownCheck() {
  disconnected_shutdown_policy::Observation observed{};
  portENTER_CRITICAL(&idleAdmissionMux);
  observed.completedWrites = completedBleWrites.load();
  observed.linkGeneration = idleShutdownLink.generation;
  const bool closed = shutdownWritesClosed.load();
  portEXIT_CRITICAL(&idleAdmissionMux);
  if (closed) return observed;
  // Bound passes so continuous idle traffic (stationary GPS, repeated
  // settings, status polls) can never spin or defeat sleep, while a short
  // burst of queued commands (route, DTRN, screen config, settings) is
  // applied before ShutdownDue commits.
  constexpr uint8_t kMaxDrainPasses = 4;
  for (uint8_t pass = 0; pass < kMaxDrainPasses && hasPendingInboundBleInput();
       ++pass) {
    process();
  }
  return observed;
}

bool BLENavigationServer::tryCommitIdleShutdown(
    disconnected_shutdown_policy::Observation observed) {
  if (hasPendingInboundBleInput()) return false;
  // A late write, admission, or disconnect invalidates this one sample.
  // Leave the original deadline intact and re-evaluate on the next loop,
  // without dropping accepted input.
  portENTER_CRITICAL(&idleAdmissionMux);
  const bool ready = !shutdownWritesClosed.load() &&
                     shutdownWritesInFlight.load() == 0 &&
                     completedBleWrites.load() == observed.completedWrites &&
                     idleShutdownLink.commit(observed.linkGeneration);
  if (ready) shutdownWritesClosed.store(true);
  portEXIT_CRITICAL(&idleAdmissionMux);
  if (ready) beginShutdownBleReplyDrain();
  return ready;
}

bool BLENavigationServer::rideLeaseMayHoldSleep() const {
  // A busy owner lock must not turn a ride into an idle timeout at the
  // deadline. Recheck next poll. Reading the lease never renews it.
  if (!deviceOwnershipReady || deviceOwnershipMutex == nullptr)
    return false;
  if (xSemaphoreTake(deviceOwnershipMutex, 0) != pdTRUE)
    return true;
  const bool live = deviceOwnership.rideLeaseGeneration(millis()) != 0;
  xSemaphoreGive(deviceOwnershipMutex);
  return live;
}

bool BLENavigationServer::isDiagnosticsSessionStartInProgress() const {
  return diagnosticsSessionStartInProgress.load(std::memory_order_acquire);
}

bool BLENavigationServer::isOwnershipRestartPending() const {
  return ownershipRestartRequested.load(std::memory_order_acquire);
}

bool BLENavigationServer::hasOwnershipPairingCode() {
  if (!deviceOwnershipReady || deviceOwnershipMutex == nullptr ||
      xSemaphoreTake(deviceOwnershipMutex, pdMS_TO_TICKS(50)) != pdTRUE) {
    return ownershipPairingActiveSnapshot;
  }
  const bool active = deviceOwnership.hasPairingCode();
  xSemaphoreGive(deviceOwnershipMutex);
  return active;
}

bool BLENavigationServer::isOwnershipClaimed() {
  portENTER_CRITICAL(&ownershipUiMux);
  const bool claimed = ownershipUiClaimed;
  portEXIT_CRITICAL(&ownershipUiMux);
  return claimed;
}

bool BLENavigationServer::confirmOwnershipPairing() {
#ifdef WAVESHARE_EPAPER_397
  if (!epaper::pairingPresented()) return false;
#endif
  bool confirmed = false;
  if (deviceOwnershipReady && deviceOwnershipMutex != nullptr &&
      xSemaphoreTake(deviceOwnershipMutex, pdMS_TO_TICKS(250)) == pdTRUE) {
    confirmed = deviceOwnership.confirmPairingOnDevice();
    if (confirmed) {
      notifyAuthResponse(representativeLink(),
                         "PAIR_READY|" + deviceOwnership.deviceIdHex());
    }
    xSemaphoreGive(deviceOwnershipMutex);
  }
  if (!confirmed) {
    return false;
  }
  queueOwnershipUiUpdate();
  Serial.println("BLE: Ownership pairing confirmed with physical button press");
  return true;
}

// ============================================================================
// Map Redraw Trigger (weak symbol - can be overridden by main app)
// ============================================================================

__attribute__((weak)) void requestMapRender(map_render_policy::Reason reason) {
  (void)reason;
  // Default implementation - will be overridden by mainScr.cpp
  Serial.println("BLE: requestMapRender called (default - no map linked)");
}

__attribute__((weak)) void applyDeviceScreenSettings() {
  // Default implementation - will be overridden by mainScr.cpp
}
