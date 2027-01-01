"""Replay the route foreground against current sources or --ref <git revision>.

Counts calls and compares the optimized surface with the uncached renderer on
every tick. Timing covers overlay preparation, clear and drawing only.
"""
import argparse
import json
from pathlib import Path
import subprocess as sp
import tempfile

FIXTURE = "ios-app/BikeComputer/BikeComputer/Resources/renderer-benchmark-shanghai-v1.json"
HERE = Path(__file__).resolve().parent


def between(text, first, after):
    start = text.index(first)
    return text[start:text.index(after, start)]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--ref")
    parser.add_argument("--full", action="store_true")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as work:
        temp = Path(work)
        root = HERE.parents[2]
        if args.ref:
            archive = temp / "input.tar"
            sha = sp.check_output(["git", "rev-parse", "--verify", "--end-of-options",
                                   args.ref + "^{commit}"], cwd=root, text=True).strip()
            sp.run(["git", "archive", "-o", str(archive), sha, "esp32/lib", FIXTURE],
                   cwd=root, check=True)
            sp.run(["tar", "-xf", str(archive), "-C", str(temp)], check=True)
            root = temp
        lib = root / "esp32/lib"
        fixture = json.loads((root / FIXTURE).read_text())
        data = fixture["points"]
        assert fixture["cadenceHz"] == 1 and len(data) == 120
        # The benchmark encoder converts to Int32 microdegrees with truncation.
        points = [(int(p["latitude"] * 1e6), int(p["longitude"] * 1e6)) for p in data]
        assert all(abs(a - b) < 32768 for p, q in zip(points, points[1:] + points[:1])
                   for a, b in zip(p, q))
        header = (lib / "route_overlay/route_overlay.hpp").read_text()
        body = (lib / "route_overlay/route_overlay.cpp").read_text()
        gps = (lib / "utils/src/gpsMath.cpp").read_text()
        gps_h = (lib / "utils/src/gpsMath.hpp").read_text()
        draw = between(body, "namespace {\n\ntemplate <typename Snapshot, typename DrawSegment>",
                       "void RouteOverlay::drawSnapshot(")
        draw_a8 = between(body, "void RouteOverlay::drawSnapshot(\n    const RouteSnapshot &snapshot, map_surface::Rgb565A8Surface",
                          "std::shared_ptr<const BakedRoute> RouteOverlay::bakeSnapshot")
        if "static void drawOpaqueStroke(" in body:
            draw_a8 = body[body.index("static void drawOpaqueStroke("):
                           body.index("std::shared_ptr<const BakedRoute> RouteOverlay::bakeSnapshot")]
        # Lift the pure functions out of their Arduino-dependent translation unit.
        # Count entries to the geographic conversion without changing its math.
        source = between(header, "struct GeoPoint {", "struct BakedRoute {")
        source += gps_h[gps_h.index("#define EARTH_RADIUS"):]
        source += gps[gps.index("double calcCourse("):]
        source += between(body, "namespace {\nmap_transform::WorldPoint routeWorldPoint", "RouteSnapshot RouteOverlay::snapshot()").replace(
            "const double lon =", "++conversions; const double lon =")
        source += draw + draw_a8.replace("RouteOverlay::drawSnapshot(", "drawSnapshot(")
        if "LiveRouteCache::prepare(" in body:
            source += "#define HAVE_ROUTE_CACHE 1\n"
        if "LiveRouteCache::clearPreviousAlpha(" in body:
            source += "#define HAVE_BOUNDED_CLEAR 1\n"
        if "void LiveRouteCache::draw(map_surface::Rgb565A8Surface surface, bool" in body:
            source += "#define HAVE_SMOOTH_ROUTE_CACHE 1\n"
        source += "constexpr double speed = %s;\n" % fixture["nominalSpeedMetersPerSecond"]
        source += "const GeoPoint locations[] = {" + ",".join("{%d,%d}" % p for p in points) + "};\n"
        (temp / "extracted.hpp").write_text(source)
        print("source", args.ref or "working tree", "fixture", fixture["id"], flush=True)
        for board in (175, 206):
            exe = temp / "probe"
            sp.run(["c++", "-std=c++17", "-O2", "-Wall", "-Wextra", "-Werror",
                    "-I", str(lib), "-I", str(temp), "-DWAVESHARE_AMOLED_%d" % board,
                    str(HERE / "route_foreground.cpp"), "-o", str(exe)], check=True)
            sp.run([str(exe)] + (["--full"] if args.full else []), check=True)


if __name__ == "__main__":
    main()
