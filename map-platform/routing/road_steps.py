#!/usr/bin/env python3
"""EXPERIMENT: grade a public road from its ends wherever its profile is no road's.

crossing_split.py grades the road over a waterway crossing or beside a bridge
from its ends when the terrain gives it a false step there. This tool tries
the same without a crossing: any stretch of a public, paved road whose
profile on the tiles the graph is graded with reads 30% or more over 30 m,
while a smoother reference for the same stretch reads 20% or less. It is not
part of a build unless a run asks for it (`crossing_stage.py --road-steps`),
and no planet build has; the samples and what they showed are in
road-steps-experiment.md.

How a stretch is found:

1. Every public (motorway to tertiary, unclassified, residential), paved road
   that is no bridge, tunnel or ford is sampled every 5 m, as Valhalla
   samples (bilinear between posts), 30 m past its ends onto the road that
   continues it most nearly straight. A window of 30 m that reads 30% or
   more is a steep window, and steep windows less than 30 m apart are one
   **core**.
2. The road of a core is followed up to LONGEST metres either way. The
   core's ends move outward while the 30 m beyond them read more than 20%:
   a stretch ends on ground a road can have.
3. `line`: the straight line between the two ends, which is how Valhalla
   grades a bridge, must read 20% or less. A core that is one wall of a
   hollow reads a step instead; it is joined to the nearest other core while
   the road between them stays under their line (a dip), until the line is
   plausible or the stretch is longer than the cap.
4. `opened`: opened Copernicus along the same points must read 20% or less
   over every 30 m.
5. A core that is a step into a stretch another road already got, as a side
   street's last metres down into a slot under the main road, is taken with
   it up to the point where the two meet (`side`).
6. `wide`: as `line`, and a step that no other core makes a dip of is
   widened, up to 75 m beyond each calm end, until its line reads 20%: the
   step is spread over the road around it.

`find` writes every core with both tests, so that rules and caps can be
compared without sampling again; `selected` picks the stretches of one rule.
`apply` cuts the roads at the ends of the chosen stretches and tags the
pieces between `bridge=yes` and `bicino:interpolated=step`
(crossing_split.split_way), as a second change after the crossings'.

Valhalla 3.9.2 grades a bridge edge from the terrain at its two ends and
clamps its weighted grade and its steepest slopes to 3% (elevationbuilder.cc,
`is_interpolated`). A stretch whose line climbs more than 3% therefore loses
that climb in the graph: `hiddenRise` is the height its line gains beyond 3%.

    python road_steps.py find --roads roads.osm.pbf --elevation hybrid --opened opened --out steps.json.gz
"""

import argparse
import gzip
import json
import math
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROUTING = Path(__file__).resolve().parent
sys.path.insert(0, str(ROUTING))

import crossing_split  # noqa: E402
import crossing_steps  # noqa: E402

SCHEMA = "bicino-road-steps-v1"
TAG_VALUE = "step"
STEP = crossing_steps.STEP
WINDOW = crossing_steps.WINDOW
STEEP = crossing_steps.STEEP
PLAUSIBLE = crossing_steps.PLAUSIBLE
PUBLIC_GROUPS = ("main", "minor")
# Steep windows closer than this are one core.
JOIN = 30.0
# How far a core's road is followed either way, and so the longest stretch any rule can take.
LONGEST = 1000.0
# A stretch whose road stays within this of its line is neither a dip nor a bump.
DEVIATION = 2.0
# Cores joined into one stretch at most.
JOINS = 8
# Valhalla's clamp on an edge it grades from its ends.
CLAMP = 0.03
# A point this close to a chosen stretch lies on it.
ON_STRETCH = 6.0
# The longest stretch taken only because it runs into another road's stretch.
SIDE = 200.0
# Cuts of one way closer than this are one cut.
SAME_CUT = 10.0
# The second change's new objects, beyond those of the crossings' change.
NODE_OFFSET = 50_000_000_000
WAY_OFFSET = 500_000_000
HOPS = 60
MODES = ("line", "opened", "both", "either", "wide")
# `wide`: how far beyond each calm end a step's stretch may reach for a plausible line, the crossings' reach.
WIDEN = crossing_steps.BRIDGE_SPAN


def eligible(attrs):
    return (attrs["group"] in PUBLIC_GROUPS and attrs["surface"] == "paved" and not attrs["bridge"]
            and not attrs["tunnel"] and not attrs["ford"])


def chain(roads, walker, way, reach, hops=HOPS):
    """The way's line with `reach` metres of the roads that continue it at both ends.

    Returns (points, pieces, metres before the way's first node).
    """
    lons, lats = roads.coords(way)
    last = len(lons) - 1
    lat0 = float(lats[0])
    start, end = (float(lons[0]), float(lats[0])), (float(lons[last]), float(lats[last]))
    before, before_pieces, _ = walker.walk(start, way, 0, -1, reach, lat0, hops=hops)
    after, after_pieces, _ = walker.walk(end, way, last, 1, reach, lat0, hops=hops)
    own = [(float(lon), float(lat)) for lon, lat in zip(lons, lats)]
    points = before[::-1] + own[1:] + after[1:]
    pieces = before_pieces[::-1] + [way] * last + after_pieces
    return points, pieces, crossing_steps.chain_length(before, lat0) if len(before) > 1 else 0.0


def steep_windows(heights, marked, window=WINDOW, steep=STEEP):
    """Whether the window that starts at each point reads `steep` or more, and is not wholly on a bridge."""
    import numpy as np

    steps = int(round(window / STEP))
    if len(heights) <= steps:
        return np.zeros(0, dtype=bool)
    grades = np.abs(heights[steps:] - heights[:-steps]) / window
    flagged = np.concatenate([[0], np.cumsum(marked)])
    wholly = flagged[steps + 1:] - flagged[:-steps - 1] == steps + 1
    with np.errstate(invalid="ignore"):
        return (grades >= steep) & ~wholly


def cores_of(bad, window=WINDOW, join=JOIN):
    """(first point, last point) of every core: runs of steep windows less than `join` metres apart."""
    import numpy as np

    steps, gap = int(round(window / STEP)), int(round(join / STEP))
    cores = []
    for start in np.flatnonzero(bad).tolist():
        if cores and start <= cores[-1][1] + gap:
            cores[-1][1] = start + steps
        else:
            cores.append([start, start + steps])
    return [tuple(core) for core in cores]


def grade_between(positions, heights, a, b):
    length = positions[b] - positions[a]
    return abs(heights[b] - heights[a]) / length if length > 0 else 0.0


def calm_ends(heights, a, b, window=WINDOW, plausible=PLAUSIBLE):
    """The stretch's ends moved outward while the window beyond them reads more than `plausible`.

    Returns (a, b, open): `open` when an end reached the profile's end or a point without a height before it
    found such ground.
    """
    steps, count = int(round(window / STEP)), len(heights)
    opened = False
    while True:
        if a - steps < 0 or math.isnan(heights[a - steps]):
            opened = True
            break
        if abs(heights[a] - heights[a - steps]) / window <= plausible:
            break
        a -= 1
    while True:
        if b + steps >= count or math.isnan(heights[b + steps]):
            opened = True
            break
        if abs(heights[b + steps] - heights[b]) / window <= plausible:
            break
        b += 1
    return a, b, opened


def deviation(positions, heights, a, b):
    """(metres the road lies below its line at most, metres above at most) between two points."""
    import numpy as np

    line = np.interp(positions[a:b + 1], [positions[a], positions[b]], [heights[a], heights[b]])
    difference = heights[a:b + 1] - line
    return float(max(0.0, -np.nanmin(difference))), float(max(0.0, np.nanmax(difference)))


def steepest(heights, a, b, window=WINDOW):
    """The steepest grade over `window` metres between two points; over the whole stretch if it is shorter."""
    import numpy as np

    steps = int(round(window / STEP))
    part = heights[a:b + 1]
    if np.isnan(part).any():
        return None
    if len(part) <= steps:
        return abs(part[-1] - part[0]) / max(STEP * (len(part) - 1), STEP)
    return float(np.max(np.abs(part[steps:] - part[:-steps])) / window)


def shape_of(below, above, deviation_metres=DEVIATION):
    if below >= deviation_metres and above >= deviation_metres:
        return "mixed"
    if below >= deviation_metres:
        return "dip"
    if above >= deviation_metres:
        return "bump"
    return "level"


def judge(positions, heights, opened, core, cores, longest=LONGEST, plausible=PLAUSIBLE):
    """What one core's stretch reads: its own extent, and the extent joined with other cores into a dip.

    `core` and `cores` are (first point, last point) pairs of the profile. Returns a dict with `own`, the
    core with calm ends, and `joined`, the shortest union with neighbouring cores whose line is plausible and
    that the road stays under, or None. Each holds a, b, length, lineGrade, below, above, shape, openedGrade
    and hiddenRise; `open` says an end found no calm ground.
    """
    def measure(a, b, opened_end):
        length = float(positions[b] - positions[a])
        below, above = deviation(positions, heights, a, b)
        line = grade_between(positions, heights, a, b)
        opened_grade = steepest(opened, a, b) if opened is not None else None
        return {"a": int(a), "b": int(b), "length": round(length, 1), "lineGrade": round(line, 4),
                "below": round(below, 1), "above": round(above, 1), "shape": shape_of(below, above),
                "openedGrade": None if opened_grade is None else round(opened_grade, 4),
                "hiddenRise": round(max(0.0, abs(float(heights[b] - heights[a])) - CLAMP * length), 1),
                "open": bool(opened_end)}

    import numpy as np

    a, b, is_open = calm_ends(heights, core[0], core[1])
    if np.isnan(heights[a:b + 1]).any():
        return {"own": None, "joined": None, "why": "no data"}
    own = measure(a, b, is_open)
    result = {"own": own, "joined": None, "widened": None}
    if own["length"] > longest:
        result["why"] = "longer than the reach"
        return result
    if own["lineGrade"] <= plausible:
        return result
    if not is_open:
        # A step: the shortest stretch around it, the same distance beyond both calm ends, with a plausible line.
        for further in range(1, int(WIDEN / STEP) + 1):
            low, high = a - further, b + further
            if low < 0 or high >= len(heights) or np.isnan(heights[low:high + 1]).any():
                break
            if grade_between(positions, heights, low, high) <= plausible:
                result["widened"] = measure(low, high, False)
                break
    # One wall of a hollow: join the nearest other core while the road between stays under the line.
    others = sorted((other for other in cores if other != core),
                    key=lambda other: max(other[0] - b, a - other[1]))
    taken = 0
    for other in others:
        if taken >= JOINS:
            break
        low, high = min(a, other[0]), max(b, other[1])
        low, high, joined_open = calm_ends(heights, low, high)
        if positions[high] - positions[low] > longest:
            break
        if np.isnan(heights[low:high + 1]).any():
            break
        a, b, is_open = low, high, joined_open
        taken += 1
        candidate = measure(a, b, is_open)
        if candidate["lineGrade"] <= plausible:
            if candidate["shape"] == "dip":
                candidate["cores"] = taken + 1
                result["joined"] = candidate
            break
    return result


def passes(measured, mode, cap, plausible=PLAUSIBLE, line_cap=None):
    """Whether a measured stretch is one the rule grades from its ends."""
    if measured is None or measured["open"] or measured["length"] > cap:
        return False
    line = measured["lineGrade"] <= (plausible if line_cap is None else line_cap)
    opened = measured["openedGrade"] is not None and measured["openedGrade"] <= plausible
    return {"line": line, "opened": opened, "both": line and opened, "either": line or opened, "wide": line}[mode]


def pick(core, mode, cap, line_cap=None):
    """The stretch of a judged core the rule takes: its own if that passes, else the joined dip, else None."""
    for name in ("own", "joined") + (("widened",) if mode == "wide" else ()):
        measured = core.get(name)
        if passes(measured, mode, cap, line_cap=line_cap):
            # A step taken on opened Copernicus's word alone has no plausible line of its own.
            return name
    return None


class Profiles:
    """The long profiles of the roads that hold a core, with their heights on both tile sets."""

    def __init__(self):
        self.items = []

    def add(self, **item):
        self.items.append(item)


def read_profiles(roads_pbf, elevation, opened=None, areas=None, jobs=1, longest=LONGEST, log=print):
    """Every core of the roads: (records, profiles). A record names its way, where it is and what it reads."""
    import numpy as np

    started = time.monotonic()
    roads, _, _ = crossing_steps.read_ways(roads_pbf)
    index = crossing_steps.NodeIndex(roads)
    walker = crossing_steps.Walker(roads, index)
    candidates = [way for way in range(len(roads)) if eligible(roads.attrs[way])]
    log(f"{len(roads)} roads bikes may use, {len(candidates)} public and paved "
        f"({time.monotonic() - started:.0f} s)")
    source = crossing_steps.TileDirectory(elevation)

    def sampled(ways, reach):
        parts, lons, lats = [], [], []
        for way in ways:
            points, pieces, before = chain(roads, walker, way, reach)
            lat0 = float(roads.coords(way)[1][0])
            way_lons, way_lats, marked, ids = crossing_steps.resample(points, STEP, lat0, pieces, roads)
            own_length = crossing_steps.chain_length(list(zip(*roads.coords(way))), lat0)
            parts.append((way, before, own_length, way_lons, way_lats, marked, ids))
            lons.append(way_lons)
            lats.append(way_lats)
        if not parts:
            return [], np.zeros(0), np.zeros(0)
        return parts, np.concatenate(lons), np.concatenate(lats)

    # First every road with one window beyond its ends, then the long profile of those with a steep window.
    parts, lons, lats = sampled(candidates, WINDOW)
    heights, _ = crossing_steps.sample_heights(source, lons, lats, jobs=jobs, log=lambda _: None)
    steep_ways, offset = [], 0
    for way, _, _, way_lons, _, marked, _ in parts:
        count = len(way_lons)
        profile = crossing_steps.bridge_runs(heights[offset:offset + count], marked)
        offset += count
        if steep_windows(profile, marked).any():
            steep_ways.append(way)
    log(f"{len(steep_ways)} of them read {STEEP:.0%} or more over {WINDOW:.0f} m somewhere "
        f"({time.monotonic() - started:.0f} s)")

    parts, lons, lats = sampled(steep_ways, longest + 2 * WINDOW)
    heights, _ = crossing_steps.sample_heights(source, lons, lats, jobs=jobs, log=lambda _: None)
    opened_heights = None
    if opened is not None:
        opened_heights, _ = crossing_steps.sample_heights(crossing_steps.TileDirectory(opened), lons, lats,
                                                          jobs=jobs, log=lambda _: None)
    records, profiles, offset = [], Profiles(), 0
    for way, before, own_length, way_lons, way_lats, marked, ids in parts:
        count = len(way_lons)
        own = slice(offset, offset + count)
        offset += count
        profile = crossing_steps.bridge_runs(heights[own], marked)
        positions = STEP * np.arange(count) - before
        reference = None if opened_heights is None else opened_heights[own]
        bad = steep_windows(profile, marked)
        cores = cores_of(bad)
        attrs = roads.attrs[way]
        number = len(profiles.items)
        kept = False
        middles = positions[:len(bad)] + WINDOW / 2
        on_way = bad & (middles >= -STEP / 2) & (middles <= own_length + STEP / 2)
        for core in cores:
            # A core none of whose steep windows lies on the way belongs to the road it lies on. One that
            # reaches onto the next road is found from both, and `selected` takes it once.
            if not on_way[core[0]:core[1]].any():
                continue
            at = int(core[0] + np.flatnonzero(on_way[core[0]:core[1]])[0]) + int(round(WINDOW / STEP)) // 2
            if areas is not None and crossing_steps.area_of(areas, float(way_lons[at]), float(way_lats[at])) is None:
                continue
            judged = judge(positions, profile, reference, core, cores, longest=longest)
            core_grade = steepest(profile, core[0], core[1])
            records.append({
                "way": int(roads.ids[way]), "name": attrs["name"], "highway": attrs["highway"],
                "lon": round(float(way_lons[at]), 6), "lat": round(float(way_lats[at]), 6),
                "profile": number, "core": [int(core[0]), int(core[1])],
                "grade": None if core_grade is None else round(core_grade, 4), **judged,
            })
            kept = True
        if kept:
            profiles.add(way=int(roads.ids[way]), lons=way_lons, lats=way_lats, ids=ids, positions=positions,
                         heights=profile, opened=reference)
    log(f"{len(records)} cores on {len(profiles.items)} roads ({time.monotonic() - started:.0f} s)")
    return records, profiles


def selected(records, profiles, mode="line", cap=300.0, line_cap=None, side=True):
    """The stretches a rule takes: (ways, lons, lats, record) each, the record with `take` and `stretch`.

    With `side`, a core the rule leaves, whose road meets a stretch the rule took within SIDE metres, is
    taken from its calm end to the meeting point: a side street's last metres into the hollow under another
    road.
    """
    import numpy as np
    import shapely

    chosen, left = [], []
    for record in records:
        take = pick(record, mode, cap, line_cap)
        if take is None:
            left.append(record)
            continue
        measured = record[take]
        chosen.append({**record, "take": take, "stretch": measured})
    if side and chosen and left:
        lines = []
        for record in chosen:
            profile, measured = profiles.items[record["profile"]], record["stretch"]
            part = slice(measured["a"], measured["b"] + 1)
            lines.append(shapely.linestrings(np.column_stack([profile["lons"][part], profile["lats"][part]])))
        tree = shapely.STRtree(lines)
        for record in left:
            own = record.get("own")
            if own is None:
                continue
            profile = profiles.items[record["profile"]]
            lat0 = float(profile["lats"][own["a"]])
            within = ON_STRETCH / crossing_steps.METRES_PER_DEGREE_LATITUDE
            count = len(profile["lons"])
            points = shapely.points(np.column_stack([profile["lons"], profile["lats"]]))
            near = np.zeros(count, dtype=bool)
            hits = tree.query(points, predicate="dwithin", distance=within / math.cos(math.radians(lat0)))
            for point, line in zip(*hits):
                x, y = crossing_split.metres(profile["lons"][point], profile["lats"][point], lat0)
                xs, ys = crossing_split.metres(*shapely.get_coordinates(lines[line]).T, lat0)
                if np.min(np.hypot(xs - x, ys - y)) <= ON_STRETCH:
                    near[point] = True
            # The first point on a taken stretch, going out from the core on either side.
            best, reach = None, min(cap, SIDE)
            for direction, start in ((1, own["b"]), (-1, own["a"])):
                at = start
                while 0 <= at < count and abs(profile["positions"][at] - profile["positions"][start]) <= reach:
                    if near[at]:
                        a, b = (own["a"], at) if direction > 0 else (at, own["b"])
                        length = float(profile["positions"][b] - profile["positions"][a])
                        if length <= reach and (best is None or length < best[2]):
                            best = (a, b, length)
                        break
                    at += direction
            if best is None:
                continue
            a, b, length = best
            below, above = deviation(profile["positions"], profile["heights"], a, b)
            rise = abs(float(profile["heights"][b] - profile["heights"][a]))
            chosen.append({**record, "take": "side", "stretch": {
                "a": int(a), "b": int(b), "length": round(length, 1),
                "lineGrade": round(rise / length, 4) if length else 0.0, "below": round(below, 1),
                "above": round(above, 1), "shape": "side", "openedGrade": own["openedGrade"],
                "hiddenRise": 0.0, "open": False}})
    found, ends = [], []
    for record in sorted(chosen, key=lambda record: -record["stretch"]["length"]):
        profile, measured = profiles.items[record["profile"]], record["stretch"]
        part = slice(measured["a"], measured["b"] + 1)
        lons, lats = profile["lons"][part], profile["lats"][part]
        # The same stretch found from two roads, or from both of a divided road's ends, is one.
        first, last = (float(lons[0]), float(lats[0])), (float(lons[-1]), float(lats[-1]))
        if any(_apart(first, a) <= SAME_CUT and _apart(last, b) <= SAME_CUT
               or _apart(first, b) <= SAME_CUT and _apart(last, a) <= SAME_CUT for a, b in ends):
            continue
        ends.append((first, last))
        found.append((profile["ids"][part], lons, lats, record))
    return found


def _apart(a, b):
    ax, ay = crossing_split.metres(a[0], a[1], a[1])
    bx, by = crossing_split.metres(b[0], b[1], a[1])
    return math.hypot(ax - bx, ay - by)


def summary(found):
    """Counts of the chosen stretches, for a report."""
    by_shape, ways = {}, set()
    for *_, record in found:
        shape = record["stretch"]["shape"]
        by_shape[shape] = by_shape.get(shape, 0) + 1
        ways.add(record["way"])
    lengths = [record["stretch"]["length"] for *_, record in found]
    return {
        "stretches": len(found), "ways": len(ways), "metres": round(sum(lengths)),
        "longest": max(lengths, default=0), "byShape": by_shape,
        "hiddenRise": round(sum(record["stretch"]["hiddenRise"] for *_, record in found), 1),
        "lineOver6Percent": sum(1 for *_, record in found if record["stretch"]["lineGrade"] > 0.06
                                and record["stretch"]["shape"] != "side"),
        "metresLineOver6Percent": round(sum(record["stretch"]["length"] for *_, record in found
                                            if record["stretch"]["lineGrade"] > 0.06
                                            and record["stretch"]["shape"] != "side")),
    }


def apply(roads, found, out, work=None, log=print):
    """Write `out`: `roads` with every chosen stretch cut at its ends and graded from them; returns counts."""
    import numpy as np

    stretches = [(np.asarray(ways), np.asarray(lons), np.asarray(lats), True) for ways, lons, lats, _ in found]
    plans = crossing_split.plan_ways(stretches)
    for plan in plans.values():
        # Two stretches that end at nearly the same place cut the way once.
        cuts = []
        for cut in plan["cuts"]:
            x, y = crossing_split.metres(cut[0], cut[1], cut[1])
            if all(math.hypot(x - other[0], y - other[1]) > SAME_CUT
                   for other in (crossing_split.metres(c[0], c[1], cut[1]) for c in cuts)):
                cuts.append(cut)
        plan["cuts"] = cuts
    with tempfile.TemporaryDirectory(dir=work) as scratch:
        scratch = Path(scratch)
        ways, relations, via_ways = crossing_split.read_objects(roads, set(plans), scratch) if plans else ({}, [], {})
        guarded_nodes, guarded_ways = crossing_split.restriction_guards(relations, via_ways)
        ids = crossing_split.Ids()
        ids.node += NODE_OFFSET
        ids.way += WAY_OFFSET
        made, created, modified, replacement, graded, metres_graded = [], [], [], {}, 0, 0.0
        for way_id in sorted(ways):
            if way_id in guarded_ways:
                continue
            way = ways[way_id]
            pieces, nodes = crossing_split.split_way(way_id, way["nodes"], way["tags"], plans[way_id], ids,
                                                     guarded_nodes, value=TAG_VALUE)
            if len(pieces) == 1 and pieces[0][2] == way["tags"]:
                continue
            made.extend(nodes)
            graded += sum(1 for piece in pieces if piece[2].get(crossing_split.TAG) == TAG_VALUE)
            where = {ref: (lon, lat) for ref, lon, lat in list(way["nodes"]) + nodes}
            for _, refs, piece_tags in pieces:
                if piece_tags.get(crossing_split.TAG) == TAG_VALUE:
                    metres_graded += crossing_steps.chain_length([where[ref] for ref in refs], where[refs[0]][1])
            modified.append((pieces[0][0], pieces[0][1], pieces[0][2], way["version"] + 1))
            created.extend((piece_id, refs, tags, 1) for piece_id, refs, tags in pieces[1:])
            replacement[way_id] = pieces
        changed = []
        for relation in relations:
            members = crossing_split.members_after(relation, replacement, via_ways)
            if members is not None:
                changed.append({**relation, "members": members, "version": relation["version"] + 1})
        change = Path(out).with_name(Path(out).name.split(".")[0] + ".osc")
        change.write_text(crossing_split.change_xml(made, created, modified, changed))
        subprocess.run(["osmium", "apply-changes", str(roads), str(change), "-o", str(out), "--overwrite"],
                       check=True)
    counts = {"waysChanged": len(replacement), "piecesGradedFromEnds": graded,
              "metresGradedFromEnds": round(metres_graded), "newNodes": len(made),
              "newWays": len(created), "relationsChanged": len(changed),
              "waysNotFound": len(set(plans) - set(ways))}
    log(f"{len(found)} stretches: {graded} pieces of {len(replacement)} ways graded from their ends, "
        f"{len(made)} new nodes, {len(created)} new ways, {len(changed)} relations changed")
    return counts


def parse_rule(text):
    """MODE:CAP[:LINE] as in line:300 or line:300:0.1: the reference, the longest stretch in metres and, for
    `line`, `both` and `either`, the steepest line taken, 0.2 if not given."""
    parts = text.split(":")
    if len(parts) not in (2, 3) or parts[0] not in MODES:
        raise ValueError(f"a rule is MODE:CAP[:LINE] with MODE one of {', '.join(MODES)}, not {text!r}")
    cap = float(parts[1])
    line_cap = float(parts[2]) if len(parts) == 3 else None
    if not STEP <= cap <= LONGEST or (line_cap is not None and not 0 < line_cap <= PLAUSIBLE):
        raise ValueError(f"a rule's cap is {STEP:.0f} to {LONGEST:.0f} m and its line at most {PLAUSIBLE}, "
                         f"not {text!r}")
    return {"mode": parts[0], "cap": cap, "lineCap": line_cap}


def rule_of(rule):
    return {**rule, "windowMetres": WINDOW, "steep": STEEP, "plausible": PLAUSIBLE, "joinMetres": JOIN,
            "reachMetres": LONGEST, "clamp": CLAMP, "roads": "public and paved, no bridge, tunnel or ford",
            "tag": {crossing_split.TAG: TAG_VALUE, "bridge": "yes"}}


def run(roads, elevation, opened, out, rule, areas=None, work=None, jobs=1, log=print):
    """Grade the stretches `rule` takes from their ends: writes `out` and returns (record, chosen records)."""
    records, profiles = read_profiles(roads, elevation, opened, areas=areas, jobs=jobs, log=log)
    found = selected(records, profiles, rule["mode"], rule["cap"], rule["lineCap"])
    counts = apply(roads, found, out, work=work, log=log)
    record = {"schema": SCHEMA, "rule": rule_of(rule), "cores": len(records), **summary(found), **counts,
              "out": crossing_split.file_identity(out)}
    return record, [record_ for *_, record_ in found]


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    finding = commands.add_parser("find", help="Write every core of the roads with what each rule would read")
    finding.add_argument("--roads", required=True, type=Path)
    finding.add_argument("--elevation", required=True, type=Path, help="The tiles the graph is graded with")
    finding.add_argument("--opened", type=Path, help="The opened Copernicus tiles, for the `opened` test")
    finding.add_argument("--out", required=True, type=Path)
    finding.add_argument("--jobs", type=int, default=1)
    args = parser.parse_args(argv)
    records, profiles = read_profiles(args.roads, args.elevation, args.opened, jobs=args.jobs)
    document = {"schema": SCHEMA, "rule": rule_of({}), "cores": records,
                "profiles": [{"way": item["way"],
                              "lons": [round(float(value), 7) for value in item["lons"]],
                              "lats": [round(float(value), 7) for value in item["lats"]],
                              "ids": [int(value) for value in item["ids"]],
                              "positions": [round(float(value), 1) for value in item["positions"]],
                              "heights": [None if math.isnan(value) else round(float(value), 1)
                                          for value in item["heights"]],
                              "opened": None if item["opened"] is None else
                              [None if math.isnan(value) else round(float(value), 1) for value in item["opened"]]}
                             for item in profiles.items]}
    with gzip.open(args.out, "wt") as stream:
        json.dump(document, stream)


if __name__ == "__main__":
    main()
