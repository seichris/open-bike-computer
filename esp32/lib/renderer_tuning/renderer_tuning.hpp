#pragma once

#include <cstddef>
#include <cstdint>
#include <cstring>
#include <initializer_list>

namespace renderer_tuning {

enum class Profile : uint8_t {
  Flat = 0,
  Current = 1,
  Medium = 2,
  High = 3,
#if defined(WAVESHARE_AMOLED_175) && defined(DEVICE_REMOTE_DEBUG) && DEVICE_REMOTE_DEBUG
  Visible = 4,
  VisibleMax = 5,
  SingaporeColor = 6,
  SingaporeRoofs = 7,
  SingaporeMuted = 8,
  SingaporeLighting = 9,
  SingaporeMaterials = 10,
  SingaporeStreetWidths = 11,
  SingaporeStreetSurfaces = 12,
  SingaporeJoinedStreets = 13,
#endif
};

struct BuildingQuotas {
  size_t maximumRecords = 96;
  size_t maximumPoints = 8192;
  uint64_t maximumProjectedPixels = 220000;
  size_t maximumExtrudedRecords = 32;
  size_t maximumExtrudedPoints = 3072;
  uint64_t maximumExtrudedPixels = 90000;
};

struct Definition {
  Profile profile = Profile::Current;
  const char *name = "current";
  BuildingQuotas buildings{};
  uint32_t minimumExtrusionAreaPixels = 6;
  bool cullOffscreenBuildings = false;
};

constexpr Definition kFlat{
    Profile::Flat,
    "flat",
    {96, 8192, 220000, 0, 0, 0},
    6,
};

constexpr Definition kCurrent{
    Profile::Current,
    "current",
    {96, 8192, 220000, 32, 3072, 90000},
    6,
};

constexpr Definition kMedium{
    Profile::Medium,
    "medium",
    {96, 8192, 220000, 40, 3840, 112500},
    6,
};

constexpr Definition kHigh{
    Profile::High,
    "high",
#if defined(WAVESHARE_AMOLED_175) && defined(DEVICE_REMOTE_DEBUG) && DEVICE_REMOTE_DEBUG
    // The 1.75 Singapore capture can admit the full bounded candidate set.
    {384, 32768, 880000, 384, 32768, 880000},
#else
    {96, 8192, 220000, 48, 4608, 135000},
#endif
    6,
};

#if defined(WAVESHARE_AMOLED_175) && defined(DEVICE_REMOTE_DEBUG) && DEVICE_REMOTE_DEBUG
constexpr Definition kVisible{
    Profile::Visible, "visible-384", {384, 32768, 880000, 384, 32768, 880000},
    6, true,
};

constexpr Definition kVisibleMax{
    Profile::VisibleMax, "visible-max",
    {2048, 131072, 3520000, 2048, 131072, 3520000},
    6, true,
};
constexpr Definition kSingaporeColor{
    Profile::SingaporeColor, "singapore-color", kVisibleMax.buildings,
    kVisibleMax.minimumExtrusionAreaPixels, true,
};
constexpr Definition kSingaporeRoofs{
    Profile::SingaporeRoofs, "singapore-roofs", kVisibleMax.buildings,
    kVisibleMax.minimumExtrusionAreaPixels, true,
};
constexpr Definition kSingaporeMuted{
    Profile::SingaporeMuted, "singapore-muted", kVisibleMax.buildings,
    kVisibleMax.minimumExtrusionAreaPixels, true,
};
constexpr Definition kSingaporeLighting{
    Profile::SingaporeLighting, "singapore-lighting", kVisibleMax.buildings,
    kVisibleMax.minimumExtrusionAreaPixels, true,
};
constexpr Definition kSingaporeMaterials{
    Profile::SingaporeMaterials, "singapore-materials", kVisibleMax.buildings,
    kVisibleMax.minimumExtrusionAreaPixels, true,
};

constexpr Definition kSingaporeStreetWidths{
    Profile::SingaporeStreetWidths, "singapore-street-widths", kVisibleMax.buildings,
    kVisibleMax.minimumExtrusionAreaPixels, true,
};
constexpr Definition kSingaporeStreetSurfaces{
    Profile::SingaporeStreetSurfaces, "singapore-street-surfaces", kVisibleMax.buildings,
    kVisibleMax.minimumExtrusionAreaPixels, true,
};
constexpr Definition kSingaporeJoinedStreets{
    Profile::SingaporeJoinedStreets, "singapore-joined-streets", kVisibleMax.buildings,
    kVisibleMax.minimumExtrusionAreaPixels, true,
};

inline bool isSingaporeArchitecturalPalette(Profile profile) {
  return profile == Profile::SingaporeMuted ||
         profile == Profile::SingaporeLighting ||
         profile == Profile::SingaporeMaterials;
}
#endif

inline const Definition &definition(Profile profile) {
  switch (profile) {
  case Profile::Flat:
    return kFlat;
  case Profile::Medium:
    return kMedium;
  case Profile::High:
    return kHigh;
#if defined(WAVESHARE_AMOLED_175) && defined(DEVICE_REMOTE_DEBUG) && DEVICE_REMOTE_DEBUG
  case Profile::Visible:
    return kVisible;
  case Profile::VisibleMax:
    return kVisibleMax;
  case Profile::SingaporeColor:
    return kSingaporeColor;
  case Profile::SingaporeRoofs:
    return kSingaporeRoofs;
  case Profile::SingaporeMuted:
    return kSingaporeMuted;
  case Profile::SingaporeLighting:
    return kSingaporeLighting;
  case Profile::SingaporeMaterials:
    return kSingaporeMaterials;
  case Profile::SingaporeStreetWidths:
    return kSingaporeStreetWidths;
  case Profile::SingaporeStreetSurfaces:
    return kSingaporeStreetSurfaces;
  case Profile::SingaporeJoinedStreets:
    return kSingaporeJoinedStreets;
#endif
  case Profile::Current:
  default:
    return kCurrent;
  }
}

inline const char *name(Profile profile) { return definition(profile).name; }

inline bool parse(const char *value, Profile &profile) {
  if (value == nullptr)
    return false;
  constexpr const Definition *profiles[] = {
      &kFlat, &kCurrent, &kMedium, &kHigh,
#if defined(WAVESHARE_AMOLED_175) && defined(DEVICE_REMOTE_DEBUG) && DEVICE_REMOTE_DEBUG
      &kVisible, &kVisibleMax, &kSingaporeColor, &kSingaporeRoofs,
      &kSingaporeMuted, &kSingaporeLighting, &kSingaporeMaterials,
      &kSingaporeStreetWidths, &kSingaporeStreetSurfaces, &kSingaporeJoinedStreets,
#endif
  };
  for (const Definition *candidate : profiles) {
    if (std::strcmp(value, candidate->name) == 0) {
      profile = candidate->profile;
      return true;
    }
  }
  return false;
}

inline uint64_t fingerprint(const Definition &value) {
  uint64_t hash = 1469598103934665603ULL;
  const auto mix = [&hash](uint64_t part) {
    hash ^= part;
    hash *= 1099511628211ULL;
  };
  mix(static_cast<uint8_t>(value.profile));
  mix(value.buildings.maximumRecords);
  mix(value.buildings.maximumPoints);
  mix(value.buildings.maximumProjectedPixels);
  mix(value.buildings.maximumExtrudedRecords);
  mix(value.buildings.maximumExtrudedPoints);
  mix(value.buildings.maximumExtrudedPixels);
  mix(value.minimumExtrusionAreaPixels);
  if (value.cullOffscreenBuildings)
    mix(1);
  return hash;
}

} // namespace renderer_tuning
