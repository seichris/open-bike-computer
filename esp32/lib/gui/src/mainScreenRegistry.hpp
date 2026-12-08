#pragma once

#include "mainScreenTypes.hpp"
#include "../../ble_navigation/ride_ble_protocol.generated.hpp"
#include "../../ble_navigation/map_profile_protocol.hpp"
#include "../../world_radio/world_radio_config.hpp"
#include "../../route_elevation/route_elevation_config.hpp"

#include <array>
#include <cstddef>
#include <cstdint>

namespace main_screen_registry {

using DeviceScreenId = ride_ble_protocol_generated::ScreenType;

struct Descriptor {
  tileName tile;
  DeviceScreenId deviceScreen;
  bool mapBacked;
  const char *debugName;
};

inline constexpr std::size_t SCREEN_COUNT =
    9 + (world_radio_config::ENABLED ? 1 : 0) +
    (route_elevation_config::ENABLED ? 1 : 0) +
    (map_profile_protocol::POIS_RUNTIME_ENABLED ? 1 : 0);

inline constexpr std::array<Descriptor, SCREEN_COUNT> SCREENS{{
    {MAP_GUIDANCE, DeviceScreenId::MapPlusNavigation, true,
     "map guidance"},
    {RIDESTATS, DeviceScreenId::RideStats, false, "ride telemetry"},
    {POWER_CADENCE, DeviceScreenId::PowerCadence, false, "power and cadence"},
    {SPEED, DeviceScreenId::Speed, false, "speed"},
#if ROUTE_ELEVATION_SCREEN_ENABLED
    {ELEVATION, DeviceScreenId::Elevation, false, "elevation"},
#endif
    {MAP, DeviceScreenId::Map, true, "map"},
#if MAP_POIS_RUNTIME_ENABLED
    {NEARBY, DeviceScreenId::Nearby, true, "nearby"},
#endif
    {NAV, DeviceScreenId::Navigation, false, "navigation"},
#if defined(FIRMWARE_DIAGNOSTICS) && FIRMWARE_DIAGNOSTICS
    {WORLD_RADIO, DeviceScreenId::WorldRadio, false, "world radio"},
#endif
    {BATTERY_STATUS, DeviceScreenId::BatteryStatus, false, "battery status"},
    {CLOCK, DeviceScreenId::Clock, false, "clock"},
    {MUSIC, DeviceScreenId::Music, false, "music"},
}};

constexpr uint8_t screenBit(DeviceScreenId id) {
  // Screens above bit 7 are available only through configurable instances.
  const auto index = static_cast<uint8_t>(id);
  return index < 8 ? static_cast<uint8_t>(1U << index) : 0;
}

constexpr uint8_t supportedMask() {
  uint8_t mask = 0;
  for (const Descriptor &screen : SCREENS) {
    mask = static_cast<uint8_t>(mask | screenBit(screen.deviceScreen));
  }
  return mask;
}

inline constexpr uint8_t SUPPORTED_MASK = supportedMask();
// Extension screens are opt-in, matching DEVICE_SCREEN_DEFAULT_MASK.
inline constexpr uint8_t DEFAULT_MASK = static_cast<uint8_t>(
    SUPPORTED_MASK &
    ~(screenBit(DeviceScreenId::WorldRadio) |
      screenBit(DeviceScreenId::Elevation) |
      screenBit(DeviceScreenId::Nearby)));

constexpr const Descriptor *descriptorForTile(tileName tile) {
  for (const Descriptor &screen : SCREENS) {
    if (screen.tile == tile) {
      return &screen;
    }
  }
  return nullptr;
}

constexpr const Descriptor *descriptorForDeviceScreen(uint8_t deviceScreen) {
  for (const Descriptor &screen : SCREENS) {
    if (static_cast<uint8_t>(screen.deviceScreen) == deviceScreen) {
      return &screen;
    }
  }
  return nullptr;
}

constexpr bool isMapBacked(tileName tile) {
  const Descriptor *screen = descriptorForTile(tile);
  return screen != nullptr && screen->mapBacked;
}

constexpr uint8_t deviceScreenForTile(
    tileName tile,
    DeviceScreenId fallback = DeviceScreenId::Map) {
  const Descriptor *screen = descriptorForTile(tile);
  return screen == nullptr ? static_cast<uint8_t>(fallback)
                           : static_cast<uint8_t>(screen->deviceScreen);
}

constexpr tileName tileForDeviceScreen(uint8_t deviceScreen,
                                       tileName fallback = MAP) {
  const Descriptor *screen = descriptorForDeviceScreen(deviceScreen);
  return screen == nullptr ? fallback : screen->tile;
}

constexpr uint8_t normalizedMask(uint8_t mask) {
  const uint8_t supported = static_cast<uint8_t>(mask & SUPPORTED_MASK);
  return supported == 0 ? DEFAULT_MASK : supported;
}

constexpr bool isEnabled(tileName tile, uint8_t enabledMask) {
  return (normalizedMask(enabledMask) &
          screenBit(static_cast<DeviceScreenId>(deviceScreenForTile(tile)))) != 0;
}

constexpr uint8_t normalizedDefault(uint8_t requested, uint8_t enabledMask) {
  const uint8_t normalized = normalizedMask(enabledMask);
  const Descriptor *requestedScreen = descriptorForDeviceScreen(requested);
  if (requestedScreen != nullptr &&
      (normalized & screenBit(requestedScreen->deviceScreen)) != 0) {
    return requested;
  }
  for (const Descriptor &screen : SCREENS) {
    if ((normalized & screenBit(screen.deviceScreen)) != 0) {
      return static_cast<uint8_t>(screen.deviceScreen);
    }
  }
  return static_cast<uint8_t>(DeviceScreenId::MapPlusNavigation);
}

constexpr tileName nextEnabled(tileName current, uint8_t enabledMask) {
  const uint8_t normalized = normalizedMask(enabledMask);
  std::size_t currentIndex = 0;
  const uint8_t currentDeviceScreen = deviceScreenForTile(current);
  for (std::size_t index = 0; index < SCREENS.size(); ++index) {
    if (static_cast<uint8_t>(SCREENS[index].deviceScreen) ==
        currentDeviceScreen) {
      currentIndex = index;
      break;
    }
  }
  for (std::size_t offset = 1; offset <= SCREENS.size(); ++offset) {
    const Descriptor &candidate =
        SCREENS[(currentIndex + offset) % SCREENS.size()];
    if ((normalized & screenBit(candidate.deviceScreen)) != 0) {
      return candidate.tile;
    }
  }
  return tileForDeviceScreen(normalizedDefault(
      static_cast<uint8_t>(DeviceScreenId::MapPlusNavigation), normalized));
}

constexpr tileName previousEnabled(tileName current, uint8_t enabledMask) {
  const uint8_t normalized = normalizedMask(enabledMask);
  std::size_t currentIndex = 0;
  const uint8_t currentDeviceScreen = deviceScreenForTile(current);
  for (std::size_t index = 0; index < SCREENS.size(); ++index) {
    if (static_cast<uint8_t>(SCREENS[index].deviceScreen) ==
        currentDeviceScreen) {
      currentIndex = index;
      break;
    }
  }
  for (std::size_t offset = 1; offset <= SCREENS.size(); ++offset) {
    const Descriptor &candidate =
        SCREENS[(currentIndex + SCREENS.size() - offset) % SCREENS.size()];
    if ((normalized & screenBit(candidate.deviceScreen)) != 0) {
      return candidate.tile;
    }
  }
  return tileForDeviceScreen(normalizedDefault(
      static_cast<uint8_t>(DeviceScreenId::MapPlusNavigation), normalized));
}

constexpr bool nextEnabledMapBacked(tileName current, uint8_t enabledMask,
                                    tileName &next) {
  const uint8_t normalized = normalizedMask(enabledMask);
  std::size_t currentIndex = 0;
  const uint8_t currentDeviceScreen = deviceScreenForTile(current);
  for (std::size_t index = 0; index < SCREENS.size(); ++index) {
    if (static_cast<uint8_t>(SCREENS[index].deviceScreen) ==
        currentDeviceScreen) {
      currentIndex = index;
      break;
    }
  }
  for (std::size_t offset = 1; offset <= SCREENS.size(); ++offset) {
    const Descriptor &candidate =
        SCREENS[(currentIndex + offset) % SCREENS.size()];
    if (candidate.mapBacked &&
        (normalized & screenBit(candidate.deviceScreen)) != 0) {
      next = candidate.tile;
      return true;
    }
  }
  return false;
}

} // namespace main_screen_registry
