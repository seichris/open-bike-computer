#pragma once

#include "../../i18n/i18n.hpp"

#include <cstdint>
#include <cstdio>

namespace pre_connection_presentation {

struct Snapshot {
  bool claimed = false;
  bool connected = false;
  bool authenticated = false;
  bool pairingActive = false;
  bool pairingConfirmedOnDevice = false;
  uint32_t pairingCode = 0;
};

enum class Phase : uint8_t {
  Welcome,
  PairingComparison,
  PairingConfirmed,
  WaitingForIPhone,
  Connecting,
  GettingLocation,
};

enum class Group : uint8_t {
  Welcome,
  Pairing,
  Status,
};

enum class Artwork : uint8_t {
  PairingConfirmed,
  WaitingForIPhone,
  Connecting,
  GettingLocation,
  None = UINT8_MAX,
};

struct Content {
  Group group;
  Artwork artwork;
  const char *headline;
  const char *copy;
};

constexpr Phase resolve(const Snapshot &snapshot) {
  if (snapshot.connected && snapshot.pairingActive) {
    return snapshot.pairingConfirmedOnDevice ? Phase::PairingConfirmed
                                             : Phase::PairingComparison;
  }
  if (snapshot.connected && snapshot.authenticated) {
    return Phase::GettingLocation;
  }
  if (snapshot.connected) {
    return Phase::Connecting;
  }
  if (snapshot.claimed) {
    return Phase::WaitingForIPhone;
  }
  return Phase::Welcome;
}

// Ownership is loaded with BLE, which starts after the waiting screen is first
// drawn. Until BLE's first snapshot arrives, present the fail-closed claimed
// state BLE itself uses when ownership storage is unavailable, so an owned
// device never shows the add-device Welcome. An unclaimed device then moves
// to Welcome on that first snapshot.
constexpr Snapshot ownershipUnknownSnapshot() {
  return {true, false, false, false, false, 0};
}

// Which physical input confirms the pairing comparison: the AMOLED boards
// accept BOOT or the PMIC PWR key, the e-paper its center side key.
enum class ConfirmInput : uint8_t { EitherDeviceButton, CenterKey };

inline Content content(Phase phase,
                       ConfirmInput confirm = ConfirmInput::EitherDeviceButton) {
  using i18n::Text;
  using i18n::tr;
  switch (phase) {
  case Phase::Welcome:
    return {Group::Welcome, Artwork::None, tr(Text::PairingWelcomeTitle),
            tr(Text::PairingWelcomeBody)};
  case Phase::PairingComparison:
    if (confirm == ConfirmInput::CenterKey) {
      return {Group::Pairing, Artwork::None, tr(Text::PairingConfirmCodeTitle),
              tr(Text::PairingConfirmCodeBodyCenterKey)};
    }
    return {Group::Pairing, Artwork::None, tr(Text::PairingConfirmCodeTitle),
            tr(Text::PairingConfirmCodeBodyButtons)};
  case Phase::PairingConfirmed:
    return {Group::Status, Artwork::PairingConfirmed,
            tr(Text::PairingConfirmedTitle), tr(Text::PairingConfirmedBody)};
  case Phase::WaitingForIPhone:
    return {Group::Status, Artwork::WaitingForIPhone,
            tr(Text::PairingWaitingForIphoneTitle),
            tr(Text::PairingWaitingForIphoneBody)};
  case Phase::Connecting:
    return {Group::Status, Artwork::Connecting,
            tr(Text::PairingConnectingTitle), tr(Text::PairingConnectingBody)};
  case Phase::GettingLocation:
    return {Group::Status, Artwork::GettingLocation,
            tr(Text::PairingIphoneConnectedTitle),
            tr(Text::PairingGettingLocationBody)};
  }
  return {Group::Welcome, Artwork::None, "", ""};
}

constexpr bool needsUpdate(bool hasDisplayedPhase, Phase displayedPhase,
                           uint32_t displayedPairingCode, Phase nextPhase,
                           uint32_t nextPairingCode) {
  return !hasDisplayedPhase || displayedPhase != nextPhase ||
         (nextPhase == Phase::PairingComparison &&
          displayedPairingCode != nextPairingCode);
}

constexpr bool isVisibleComparisonFrame(bool waitingScreenActive,
                                        Phase displayedPhase) {
  return waitingScreenActive && displayedPhase == Phase::PairingComparison;
}

constexpr bool isPairingPresentation(Phase phase) {
  return phase == Phase::PairingComparison ||
         phase == Phase::PairingConfirmed;
}

// Showing pairing over an existing Map/Ride Stats session must not leave the
// old "GPS received" latch preventing a later return to Map. Navigation data
// received while the comparison is on-panel is deliberately ignored for
// screen entry; after pairing ends, one fresh GPS fix or route is required.
class MapReentryPolicy {
public:
  bool updatePhase(Phase phase) {
    const bool nextPairingPresentation = isPairingPresentation(phase);
    const bool enteredPairingPresentation =
        nextPairingPresentation && !pairingPresentationActive_;
    if (enteredPairingPresentation) {
      needsFreshNavigationInput_ = true;
    }
    pairingPresentationActive_ = nextPairingPresentation;
    return enteredPairingPresentation;
  }

  bool noteNavigationInput(bool navigationInputPreviouslyReceived) {
    if (pairingPresentationActive_) {
      return false;
    }
    if (!navigationInputPreviouslyReceived || needsFreshNavigationInput_) {
      needsFreshNavigationInput_ = false;
      return true;
    }
    return false;
  }

  bool allowsPendingMapEntry() const { return !pairingPresentationActive_; }
  bool needsFreshNavigationInput() const {
    return needsFreshNavigationInput_;
  }

private:
  bool pairingPresentationActive_ = false;
  bool needsFreshNavigationInput_ = false;
};

// Keep the physical comparison gate behind presentation. Firmware supplies
// the critical-section callbacks; host tests verify the ordering and every
// phase's request/cancel decision without depending on LVGL or FreeRTOS.
template <typename Present, typename RequestGate, typename CancelGate>
void presentThenUpdateComparisonGate(const Snapshot &snapshot,
                                     uint32_t pairingGeneration,
                                     Present present, RequestGate requestGate,
                                     CancelGate cancelGate) {
  const Phase phase = resolve(snapshot);
  present(snapshot, phase);
  if (phase == Phase::PairingComparison) {
    requestGate(pairingGeneration);
  } else {
    cancelGate();
  }
}

inline void formatPairingCode(uint32_t code, char (&text)[8]) {
  code %= 1000000U;
  std::snprintf(text, sizeof(text), "%03lu %03lu",
                static_cast<unsigned long>(code / 1000U),
                static_cast<unsigned long>(code % 1000U));
}

} // namespace pre_connection_presentation
