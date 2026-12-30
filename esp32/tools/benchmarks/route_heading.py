"""Count route lookups at both production call sites, with a resolver oracle.

Run tools/dev-env python esp32/tools/benchmarks/route_heading.py --ref <commit>.
The default reads the current checkout, so the same test can guard local edits.
"""
import argparse
from pathlib import Path
import subprocess as sp
import tempfile


def between(text, first, last):
    pos = text.index(first)
    return text[pos:text.index(last, pos)]


SUPPORT = r"""
#include <algorithm>
#include <array>
#include <cassert>
#include <cfloat>
#include <cmath>
#include <cstdio>
#include <cstdint>
#include "mapPresentation.hpp"
"""
ENVIRONMENT = r"""
using Resolver = map_presentation::HeadingResolver;
struct RouteOverlay {
  RouteSnapshot route;
  mutable unsigned calls = 0, segments = 0;
  bool hasRoute() const { return route.hasRoute(); }
  RouteSnapshot snapshot() const { ++calls; return route; }
  bool headingNear(double, double, uint16_t &) const;
} routeOverlay;
struct Gps {
  struct Data {
    double latitude = 31.0, longitude = 121.0;
    uint16_t heading = 0;
    bool headingValid = false;
  } gpsData;
} gps;
struct Server {
  bool legacy = false;
  bool supportsExplicitInvalidGpsHeading() const { return !legacy; }
} bleNavServer;
bool hasCurrentNavigationData() { return false; }
constexpr int rotationMode = 1, ROT_COURSE_UP = 1;
struct Outcome { bool valid; double heading; };
"""
REPLAY = r"""
static void replay(unsigned count) {
  for (unsigned i = 0; i < count; ++i)
    routeOverlay.route.points[i] = {31000000 + int(i % 7) * 70,
                                     121000000 + int(i) * 110};
  routeOverlay.route.count = count;
  uint16_t near = 0;
  assert(routeOverlay.headingNear(31.0, 121.0, near) && near != 0);
  unsigned poseCalls = 0, courseCalls = 0, segments = 0, decisions = 0;
  unsigned eligiblePose = 0, eligibleCourse = 0;
  for (unsigned sequence = 0; sequence < 32768; ++sequence) {
    Resolver reference, actual;
    uint32_t epoch = 0;
    for (unsigned step = 0; step < 3; ++step) {
      const auto mask = (sequence >> (step * 5)) & 31U;
      const bool visible = mask & 1, valid = mask & 2;
      const bool hasRoute = mask & 4, legacy = mask & 8;
      if (mask & 16) ++epoch;
      bleNavServer.legacy = legacy;
      routeOverlay.route.count = hasRoute ? count : 0;
      auto &fix = gps.gpsData;
      fix.headingValid = valid;
      // Include true north and the callers' deliberately different rules
      // for out-of-range measurements.
      fix.heading = step == 0 ? 0 : step == 1 ? 97 : 361;
      const bool measured = valid && fix.heading < 360;
      reference.setNavigationSession(visible, epoch);
      double expected = 0;
      const bool expectedValid = reference.resolve(measured, fix.heading, hasRoute, near,
                                                    expected, legacy);
      routeOverlay.calls = routeOverlay.segments = 0;
      const auto result = pose(visible, epoch, actual);
      assert(result.valid == expectedValid && result.heading == expected);
      assert(actual.valid() == reference.valid() && actual.source() == reference.source());
      poseCalls += routeOverlay.calls;
      segments += routeOverlay.segments;
      eligiblePose += visible && hasRoute && (legacy || !measured);
      routeOverlay.calls = routeOverlay.segments = 0;
      uint16_t course = 777;
      const bool found = currentCourseUpHeading(course);
      assert(found == (hasRoute || valid));
      if (found) assert(course == (hasRoute && (legacy || !valid) ? near : fix.heading % 360U));
      else assert(course == 777);
      courseCalls += routeOverlay.calls;
      segments += routeOverlay.segments;
      eligibleCourse += legacy || !valid;
      ++decisions;
    }
  }
  std::printf("points=%u decisions_per_caller=%u pose_lookups=%u course_lookups=%u segments=%u\n",
              count, decisions, poseCalls, courseCalls, segments);
#ifdef EXPECT_LAZY
  assert(poseCalls == eligiblePose && courseCalls == eligibleCourse);
#else
  assert(poseCalls >= eligiblePose && courseCalls >= eligibleCourse);
#endif
}
int main() {
  replay(30);
  replay(128);
  std::puts("Heading, validity, source and session checks passed.");
}
"""


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--ref")
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[3]
    sha = sp.check_output(["git", "rev-parse", "--verify", "--end-of-options",
                           args.ref + "^{commit}"], cwd=root, text=True).strip() if args.ref else None

    def read(name):
        path = "esp32/lib/" + name
        if sha:
            return sp.check_output(["git", "show", sha + ":" + path], cwd=root, text=True)
        return (root / path).read_text()

    header = read("route_overlay/route_overlay.hpp")
    renderer = read("maps/src/maps.cpp")
    pose = between(renderer[renderer.index("void Maps::updatePresentedPoseForScreen("):],
                   "  const bool routeActive =", "  const BLEDebugStats bleStats")
    course = between(read("gui/src/mainScr.cpp"), "static bool currentCourseUpHeading(uint16_t &headingDegrees) {",
                     "static bool isMapBackedTile(")
    lookup = between(read("route_overlay/route_overlay.cpp"), "bool RouteOverlay::headingNear(",
                     "#ifndef DEG2RAD")
    assert lookup.count("    const double lat1 =") == 1
    lookup = lookup.replace("    const double lat1 =", "    ++segments;\n    const double lat1 =")
    macro = next(line for line in read("utils/src/gpsMath.hpp").splitlines()
                 if line.startswith("#define DEG2RAD"))
    gps = read("utils/src/gpsMath.cpp")
    source = SUPPORT + macro + "\n" + gps[gps.index("double calcCourse("):]
    source += between(header, "struct GeoPoint {", "/**\n * Maps points")
    source += ENVIRONMENT + lookup + course
    source += "Outcome pose(bool mapVisible, uint32_t headingSessionEpoch, Resolver &headingResolver) {\n"
    source += pose + "  return {headingValid, resolvedHeading};\n}\n"
    if not sha or "preferRoute" in pose:
        source += "#define EXPECT_LAZY 1\n"
    with tempfile.TemporaryDirectory() as work:
        unit = Path(work) / "heading.cpp"
        unit.write_text(source + REPLAY)
        (unit.parent / "mapPresentation.hpp").write_text(read("maps/src/mapPresentation.hpp"))
        exe = unit.with_suffix("")
        print("source", sha or "working tree", flush=True)
        sp.run(["c++", "-std=c++17", "-O2", "-Wall", "-Wextra", "-Werror",
                str(unit), "-o", str(exe)], check=True)
        sp.run([str(exe)], check=True)


if __name__ == "__main__":
    main()
