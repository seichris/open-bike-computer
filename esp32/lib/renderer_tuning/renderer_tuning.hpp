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
  DesignNight = 4,
  DesignDay = 5,
  DesignNightReference = 6,
  DesignNightPredictive = 7,
  DesignNightTurns = 8,
};

#if defined(MAP_NAVIGATION_DESIGN_REPLAY) && MAP_NAVIGATION_DESIGN_REPLAY
constexpr bool kDesignReplayEnabled = true;
#else
constexpr bool kDesignReplayEnabled = false;
#endif
constexpr Profile kDefaultProfile =
    kDesignReplayEnabled ? Profile::DesignNightTurns : Profile::Current;

constexpr bool isDesignReplay(Profile profile) {
  return kDesignReplayEnabled &&
         (profile == Profile::DesignNight || profile == Profile::DesignDay ||
          profile == Profile::DesignNightReference ||
          profile == Profile::DesignNightPredictive ||
          profile == Profile::DesignNightTurns);
}

constexpr bool hasCameraLead(Profile profile, bool movingGuidance) {
  if (!kDesignReplayEnabled)
    return movingGuidance;
  return profile == Profile::DesignNightPredictive ||
         profile == Profile::DesignNightTurns;
}

// Draw the view along the next street before the rider reaches the corner and
// show it once a fix confirms the turn. It needs the camera lead above.
constexpr bool preparesTurns(Profile profile, bool movingGuidance) {
  return hasCameraLead(profile, movingGuidance) &&
         (!kDesignReplayEnabled || profile == Profile::DesignNightTurns);
}

struct BuildingQuotas {
  size_t maximumRecords = 384;
  size_t maximumPoints = 20000;
  uint64_t maximumProjectedPixels = 650000;
  size_t maximumExtrudedRecords = 192;
  size_t maximumExtrudedPoints = 12000;
  uint64_t maximumExtrudedPixels = 360000;
};

struct Definition {
  Profile profile = Profile::Current;
  const char *name = "current";
  BuildingQuotas buildings{};
  uint32_t minimumExtrusionAreaPixels = 6;
};

constexpr Definition kFlat{
    Profile::Flat,
    "flat",
    {384, 20000, 650000, 0, 0, 0},
    6,
};

constexpr Definition kCurrent{
    Profile::Current,
    "current",
    {384, 20000, 650000, 192, 12000, 360000},
    6,
};

constexpr Definition kMedium{
    Profile::Medium,
    "medium",
    {384, 20000, 650000, 240, 15000, 450000},
    6,
};

constexpr Definition kHigh{
    Profile::High,
    "high",
    {384, 20000, 650000, 288, 18000, 540000},
    6,
};

constexpr Definition kDesignNight{
    Profile::DesignNight, "design-night", kCurrent.buildings, 6,
};

constexpr Definition kDesignDay{
    Profile::DesignDay, "design-day", kDesignNight.buildings, 6,
};

constexpr Definition kDesignNightReference{
    Profile::DesignNightReference, "design-night-reference", kDesignNight.buildings, 6,
};

constexpr Definition kDesignNightPredictive{
    Profile::DesignNightPredictive, "design-night-predictive", kDesignNight.buildings, 6,
};

constexpr Definition kDesignNightTurns{
    Profile::DesignNightTurns, "design-night-turns", kDesignNight.buildings, 6,
};

inline const Definition &definition(Profile profile) {
  switch (profile) {
  case Profile::Flat:
    return kFlat;
  case Profile::Medium:
    return kMedium;
  case Profile::High:
    return kHigh;
  case Profile::DesignNight:
    return kDesignNight;
  case Profile::DesignDay:
    return kDesignDay;
  case Profile::DesignNightReference:
    return kDesignNightReference;
  case Profile::DesignNightPredictive:
    return kDesignNightPredictive;
  case Profile::DesignNightTurns:
    return kDesignNightTurns;
  case Profile::Current:
  default:
    return kCurrent;
  }
}

inline const char *name(Profile profile) { return definition(profile).name; }

inline bool parse(const char *value, Profile &profile) {
  if (value == nullptr)
    return false;
  for (const Definition *candidate :
       {&kFlat, &kCurrent, &kMedium, &kHigh, &kDesignNight, &kDesignDay,
        &kDesignNightReference, &kDesignNightPredictive, &kDesignNightTurns}) {
    if ((!kDesignReplayEnabled && candidate->profile > Profile::High))
      continue;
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
  return hash;
}

} // namespace renderer_tuning
