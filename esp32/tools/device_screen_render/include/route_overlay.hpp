// Host stand-in for lib/route_overlay/route_overlay.hpp (render harness): the
// e-paper UI only asks whether a route is loaded.
#pragma once

class RouteOverlay {
public:
  bool hasRoute() const;
};
extern RouteOverlay routeOverlay;
