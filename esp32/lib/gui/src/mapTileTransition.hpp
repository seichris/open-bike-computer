#pragma once

namespace map_tile_transition {

struct State {
  bool pending = false;
  bool replacementFramePublished = false;

  constexpr void begin() {
    pending = true;
    replacementFramePublished = false;
  }

  constexpr void noteFramePublished() {
    if (pending)
      replacementFramePublished = true;
  }

  constexpr void cancel() {
    pending = false;
    replacementFramePublished = false;
  }

  constexpr bool canReveal(bool positionMoved, bool redrawPending) const {
    return pending && replacementFramePublished && !positionMoved &&
           !redrawPending;
  }

  constexpr void complete() { cancel(); }
};

struct MemoryPressurePresentation {
  bool showNotice = false;
  bool concealStaleMapTile = false;
  bool keepGuidanceOverlay = false;
};

// Keep a single transient failure non-disruptive on an active map screen, but
// once block/render allocation pressure persists, conceal the stale map raster
// behind the notice so outdated streets never sit under the position marker.
// On Map + Navigation, keep turn-by-turn guidance visible when available.
constexpr MemoryPressurePresentation evaluateMemoryPressure(
    bool mapTileActive, bool guidanceTileActive, bool hasNavigationOverlay,
    bool waitingForSurface, bool transitionPending, bool hasPublishedFrame,
    bool blockMemoryPressure, bool persistentBlockMemoryPressure) {
  if (!mapTileActive)
    return {};
  const bool showNotice =
      waitingForSurface ||
      (blockMemoryPressure &&
       (transitionPending || !hasPublishedFrame ||
        persistentBlockMemoryPressure));
  const bool concealStaleMapTile =
      !transitionPending &&
      (waitingForSurface || !hasPublishedFrame ||
       persistentBlockMemoryPressure);
  const bool keepGuidanceOverlay =
      guidanceTileActive && !transitionPending && hasNavigationOverlay;
  return {showNotice, concealStaleMapTile, keepGuidanceOverlay};
}

} // namespace map_tile_transition
