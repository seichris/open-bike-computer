# False steps on public roads as a class: an experiment

2026-12-01. City samples on a laptop through `builder/rehearse.sh`; no planet
build, no builder, nothing on the map VPS. The rule is in
[road_steps.py](road_steps.py) and runs only when a rehearsal asks for it
(`rehearse.sh --road-steps RULE`, `BICINO_ROAD_STEPS`); every planet build
leaves it off.

**Question.** [`build_graph.py --crossings`](refresh-runbook.md#false-steps-at-crossings)
grades the road over a waterway crossing from its ends when the terrain gives
it a false step there. Can the same be done for any public, paved road whose
profile is no road's, without a waterway and without touching terrain tiles,
so that false steps need no cause-by-cause fixes (`SONNY_HOLES`,
`SONNY_DEFECTS`, holding GSI back)?

**Recommendation: drop it as a fix for the class.** It fails the sample it
was meant for, and the way to make it pass flattens real roads.

- **Japan (GSI) is not fixed.** West of Tokyo the rule changed 51 stretches,
  6.3 km of road, and the terrain scan's false-step roads went from 8 to 7.
  The other seven read as one-sided steps: the road's line drops 10 to 19 m
  within 30 to 55 m and does not come back, so no straight line between
  solid ground is plausible. Of 340 implausible places on that sample's
  public roads, 260 are such steps.
- **Making steps pass costs the hills.** Widening each step until its line
  reads 20% (`wide`) brings the scan to 3 roads, but it grades 25.5 km of
  mountain road from its ends, hides 3,470 m of climb from the graph, and
  moves a hill route (the longest leg from 11.7% to 13.7% longer).
- **Opened Copernicus is no reference.** In the mountains it is not smooth
  either: it reads more than 20%, up to 75%, over 29 of the 34 stretches
  the line rule takes west of Tokyo. Where it is smooth it calls real
  streets implausible: it would flatten Filbert, Taylor and Ripley Street in
  San Francisco and Calçada da Senhora do Monte in Lisbon.
- **Valhalla clamps what the rule tags to 3%.** A stretch does not get the
  grade of its line. Any stretch whose line climbs loses that climb in the
  graph, so the rule can only ever be used where the road is nearly level.

What does work is the narrow case the crossing fix was built for, without the
waterway: a **dip** the road cannot have, with solid ground on both sides.
The straight-line rule alone brings Tenerife's TF-28 from 68% to 3% without
the hand-checked `SONNY_DEFECTS` boxes, and it changed nothing in Limousin,
Albacete, Lisbon, San Francisco, central Tokyo or Pittsburgh. If a second
defect like the TF-28 slot turns up, `line` with a 600 m cap and a line of
6% or less is a tested alternative to a box. It is not worth a place in the
chain before that: the boxes repair the heights too, which the rule does
not, and the rule's cost on a planet is not measured.

No draft pull request was opened: the rule passes samples 2 and 4, not 1.

**A second finding, which matters more: GSI is not what makes these roads
implausible.** The same box graded with opened Copernicus alone, as Japan is
graded today, stores a 60 m section of 30% or more on 234 public paved roads;
with GSI it is 32. In the box of Shikoku where x6 found most of GSI's false
steps it is 900 against 326. The terrain scan counted GSI's false steps and
cannot count Copernicus's. See
[Two mountain boxes on opened Copernicus alone](#6-two-mountain-boxes-on-opened-copernicus-alone).
The hold on GSI rests on the scan's count and should be decided again on
this measure. GSI is not clean either: in the Shikoku box a tenth of its
public road length still stores such a section, and its routes there run
longer than opened Copernicus's.

## The rule

For every public road (motorway to tertiary, unclassified, residential) that
is paved and no bridge, tunnel or ford, on the roads the crossings stage wrote:

1. The road is sampled every 5 m on the tiles the graph is graded with, as
   Valhalla samples them. A 30 m window that reads 30% or more is steep, the
   terrain scan's and the crossing count's measure, and steep windows less
   than 30 m apart are one **core**.
2. The core's ends move outward while the next 30 m beyond them read more
   than 20%, so a stretch ends on ground a road can have. The road is
   followed up to 1,000 m either way, onto the road that continues it most
   nearly straight.
3. The stretch is graded from its ends when a smoother reference for it
   reads 20% or less. Two references were tried:
   - **`line`**: the straight line between the stretch's two ends, which is
     what grading from the ends gives. One wall of a hollow has no such
     line, so it is joined to the nearest other core as long as the road
     between them lies under their line (a dip), until the line is
     plausible or the stretch is longer than the cap. A hill is never
     joined across its top.
   - **`opened`**: opened Copernicus along the same points, every 30 m of it.
4. A road that steps down into a stretch another road got, within 200 m, is
   taken up to the point where they meet (`side`): the last metres of a side
   street into the slot under the main road.
5. **`wide`**, tried only to see its cost: as `line`, and a step that no
   other core makes a dip of is widened by up to 75 m at each end, the
   crossings' reach, until its line reads 20%.

The stretch is cut at its ends and its pieces are tagged `bridge=yes` and
`bicino:interpolated=step`, with `crossing_split.py`'s cutting, as a second
change after the crossings'. The rule is written `MODE:CAP[:LINE]`:
`line:600` takes stretches up to 600 m whose line reads 20% or less,
`line:600:0.06` only those whose line reads 6% or less.

### What grading from the ends does in Valhalla

Valhalla 3.9.2 (`src/mjolnir/elevationbuilder.cc`, `is_interpolated`) reads
the terrain at the two ends of a bridge edge, and then **clamps the edge's
weighted grade and its steepest slopes to 3%**. Every edge between two
junctions inside a stretch is such an edge. So the rule does not give a
stretch the grade of its line: it gives it 3% or less. That is right for a
road across a pit, and wrong for a road that climbs: a stretch whose line
reads 16% is stored at 3%. The tables give this as **hidden climb**, the
height a stretch's line gains beyond 3%, and count the stretches whose line
reads more than 6%, the grade the gate calls steep. The crossing fix has the
same effect and keeps it small by reaching 75 m at most.

### The cap

`line` takes a hollow only when the cap spans it wall to wall. On Tenerife
the TF-28 lies in the slot for 445 m, and Camino la Fuente, which runs into
it, for 675 m. West of Tokyo the 21 walls that join into dips make stretches
of 120 to 815 m: 18 are 450 m or less, 19 are 600 m or less. With 300 m the rule takes
nothing on Tenerife; with 600 m it takes the TF-28 and the side streets;
with 1,000 m Camino la Fuente too. The samples ran with **600 m**. A longer
cap finds few more hollows and, on a real road down into a valley and out
again, more to flatten.

## Samples

Each sample ran the chain twice on the same tiles and roads: as it is, with
the crossings stage alone, and with the rule after it. "Reads 30%" counts
the public, paved roads with a core left on the roads the graded graph was
built from; "false-step roads" is the terrain scan's count on the graded
graph. Climb is the gate's: `/height` every 20 m along the hill legs'
routes, a rise counted once it reaches 3 m.

### 1. West of Tokyo and central Tokyo, with GSI

GSI is `heldBack`; a scratch copy of the tools listed it again. Central
Tokyo, the sample city, has no false step at all, so a second box was cut
from the Kanto extract where the x6 planet build found them: **Okutama**,
138.90 to 139.21 E, 35.62 to 35.95 N (Okutama, the Nippara and Kosuge
valleys), 1,839 public paved roads, four legs up its valleys.

| Okutama | As it is | `line:600` | `line:600:0.06` | `wide:600` |
|---|---|---|---|---|
| False-step roads (scan) | 8 | 7 | 8 | 3 |
| of them storing 20% or more | 8 | 7 | 8 | 3 |
| Roads that read 30% over 30 m | 202 (340 cores) | 178 (281) | 194 (318) | 33 (33) |
| Stretches changed | – | 51 on 31 roads | 18 on 12 roads | 294 on 169 roads |
| Road graded from its ends | – | 6,315 m | 2,601 m | 25,503 m |
| Longest stretch | – | 560 m | 560 m | 560 m |
| Stretches whose line reads over 6% | – | 23 (3,350 m) | 0 | 273 (23,735 m) |
| Hidden climb | – | 314 m | 12 m | 3,470 m |
| Gate (report only) | met | met | met | met |
| Longest route against ungraded | +11.7% | +11.7% | +11.7% | +13.7% |
| 6%+ share of the routes | 67% | 65% | 66% | 63% |
| Hill legs that change with `use_hills` | 2 of 4 | 2 of 4 | 2 of 4 | 2 of 4 |
| Climb, hill-avoiding / direct routes | 5,518 / 6,465 m | 5,518 / 6,465 m | 5,518 / 6,465 m | 5,518 / 6,000 m |

- **The rule fails here.** One of the eight false-step roads is taken
  (Nippara kaido, a dip of 135 m whose line reads 10%). The other seven read
  as steps, their lines 27 to 37%, and at four of them the road also ends
  or turns off before calm ground. The scan fills the hollow beside the
  road and finds a plausible road; the road's own profile has no second
  wall to span.
- **What the 340 cores are:** 260 steps with no plausible line (182 of them
  a steady 30% or more for 30 to 60 m, with nothing off the line), 35 that
  end where the road ends, 27 with a plausible line of their own and 18
  walls of a joined dip. One public paved road in nine reads 30% somewhere:
  a line drawn a few metres off a road cut into a 60 to 100% slope, and
  hairpins.
- **`line:600` flattens real climbs:** 23 of its 51 stretches have a line
  steeper than 6%, 3.4 km in all, up to 18% over 225 m (an unnamed
  residential road at 35.74009, 139.10544) and 16% over 285 m (35.82117,
  139.09358). The graph stores them at 3%. The routes and their climb did
  not change on these four legs.
- **`wide:600`** is the only variant that moves the count, and it does so by
  grading a seventh of the box's public roads from their ends. The direct
  routes then climb 465 m less: they changed, onto roads the graph now
  believes are level.

| Tokyo hills (four legs of the 2026-11-27 survey) | As it is | `line:600` | Opened Copernicus alone |
|---|---|---|---|
| False-step roads (scan) | 0 | 0 | – |
| Roads that read 30% over 30 m | 0 | 0 | – |
| Stretches changed | – | 0 | – |
| Gate (report only) | met, longest +0.4% | the same | met, longest +0.4% |
| 6%+ share of the routes | 7% | 7% | 3% |
| Climb, hill-avoiding / direct routes | 117 / 117 m | 117 / 117 m | 59 / 65 m |

The hill legs keep their climb, because the rule finds nothing to change:
GSI still gives about twice the climb of opened Copernicus (the survey's
225 m against 121 m, on a finer measure).

### 2. Valle San Lorenzo, Tenerife, without `SONNY_DEFECTS`

| | As it is (x7's tiles) | `line:600` | `line:1000` | With the defect boxes (PR 974) |
|---|---|---|---|---|
| False-step roads (scan) | 7 | 1 | 0 | – |
| of them storing 30% or more | 4 | 0 | 0 | – |
| Roads that read 30% over 30 m | 14 | 8 | 7 | – |
| Stretches changed | – | 5 on 5 roads | 5 on 5 roads | – |
| Road graded from its ends | – | 744 m | 894 m | – |
| Longest stretch | – | 445 m | 680 m | – |
| Hidden climb, lines over 6% | – | 12 m, none | 12 m, none | – |
| TF-28 stores | 68% | 3% | 3% | 2 to 5% |
| Camino la Fuente stores | 60% | 20% | 3% | 2% |
| Calle Chindia stores | 60% | 3% | 3% | 16% |
| Calle Virtud stores | 52% | 3% | 3% | – |
| Gate (report only) | met | met | met | met |
| Longest route against ungraded | +22.0% | 0.0% | 0.0% | – |
| 6%+ share of the routes | 92% | 52% | 51% | – |
| Climb over the two legs, direct routes | 243 m | 243 m | 243 m | – |

**The rule passes here.** The TF-28's two walls join into one dip of 445 m
whose line reads 6%, 59 m under it; Calle Chindia, Calle Virtud, Callejón el
Almendro and the lower end of Camino la Fuente come with it as side streets.
With the 600 m cap the upper part of Camino la Fuente keeps one edge at 20%.
The southbound leg's 22% detour around the slot is gone. The climb is the
tiles': the slot is still in them, which the boxes repair and the rule does
not. Seven roads still read 30% somewhere, the TF-28 and the TF-563 among
them: steps of 9 to 17 m within 30 to 65 m, which the rule leaves.

### 3. Limousin and Albacete hills, with `SONNY_HOLES` on

| | Limousin, as it is | with `line:600` | Albacete, as it is | with `line:600` |
|---|---|---|---|---|
| False-step roads (scan) | 0 | 0 | 0 | 0 |
| Roads that read 30% over 30 m | 0 | 0 | 0 | 0 |
| Stretches changed | – | 0 | – | 0 |
| Gate (report only) | met | met | met | met |
| Routes, longest against ungraded | 8, 0.0% | 8, 0.0% | 4, 0.0% | 4, 0.0% |
| 6%+ share of the routes | 0% | 0% | 100% | 100% |
| Climb over the legs | 6 m | 6 m | 131 m | 131 m |

No regression: with the holes filled, no public road reads 30% in either
box, and the rule has nothing to do.

### 4. Control: San Francisco and Lisbon

| | San Francisco, as it is | with `line:600` | Lisbon, as it is | with `line:600` |
|---|---|---|---|---|
| Public paved roads | 14,013 | | 21,868 | |
| Roads that read 30% over 30 m | 9 | 9 | 12 | 12 |
| False-step roads (scan) | 0 | 0 | 0 | 0 |
| **Stretches changed** | – | **0** | – | **0** |
| Gate | met | met | met | met |
| Routes, median / longest against ungraded | 8, +0.8% / +3.4% | 8, +0.8% / +3.4% | 8, +1.6% / +40.8% | 8, +1.6% / +40.8% |
| 6%+ share of the routes | 20% | 20% | 42% | 42% |
| Hill legs that change with `use_hills` | 2 of 4 | 2 of 4 | 2 of 4 | 2 of 4 |
| Climb, hill-avoiding / direct routes | 433 / 444 m | 433 / 444 m | 452 / 475 m | 452 / 475 m |

**The rule passes: it changes no stretch in either city.** A street of 15 to
25% never reads 30% over 30 m and is never looked at. The roads that do read
30% are real: in San Francisco Filbert Street (37.80028, -122.41814), Taylor
Street, Broadway and Kearny Street on Russian and Telegraph Hill, Ripley
Street and Peralta Avenue on Bernal Heights, Melrose Avenue, Glendale Street
and Day Street; in Lisbon Calçada da Senhora do Monte, Rua Marques da Silva
and ten more. Each reads a steady 29 to 31% for 30 to 65 m between two
crossings, its line is as steep as the street, and nothing joins it to
another core: `line` leaves all 21.

The other references would not:

| Would change | `opened:300` | `wide:600` |
|---|---|---|
| San Francisco | 3 stretches, 125 m: Ripley, Taylor and Filbert Street | 2 stretches, 225 m |
| Lisbon | 5 stretches, 230 m: Calçada da Senhora do Monte, Rua Marques da Silva, Rua Dom Dinis, Olho de Boi, Avenida das Forças Armadas | 9 stretches, 965 m |

### 5. Pittsburgh

| | As it is | with `line:600` |
|---|---|---|
| Public paved roads | 5,234 | |
| Crossings graded from their ends | 50 sites, 163 pieces | 50 sites, 163 pieces |
| Roads that read 30% over 30 m | 5 | 5 |
| False-step roads (scan) | 0 | 0 |
| Stretches changed | – | 0 |
| Gate | met | met |
| Routes, median / longest against ungraded | 8, 0.0% / +0.1% | 8, 0.0% / +0.1% |
| 6%+ share of the routes | 2% | 2% |
| Panther Hollow Bridge leg | 0.96 km, -0.1%, no detour | the same |

No regression against the crossings stage: its 50 sites and 163 pieces are
those of the 2026-11-28 rehearsal, the rule adds nothing, and the gate's rows
are equal. The five roads that still read 30% are Rialto Street and Toboggan
Street, real hillside streets with lines of 25 to 31%, and three approach
roads at the Armstrong Tunnel and the South 10th Street Bridge, steps of 9
to 12 m at a tunnel's end: tunnels are counted, not fixed (the runbook's
[What is not done](refresh-runbook.md#what-is-not-done)).

### 6. Two mountain boxes on opened Copernicus alone

GSI is held back because the x6 scan found 352 public roads with a false
step on it. The scan looks only where a terrain source lies under opened
Copernicus, so it says nothing about the tiles Japan is graded with instead.
The same Okutama roads, 1,945 public paved ones before the crossings stage,
were therefore graded three ways and every one traced on each graph with
`/trace_attributes`: on the opened tiles with the hybrid planet's bridge
rules and no crossing fix, which is what a hybrid planet gives an area
without a terrain source; on the GSI hybrid without the crossing fix; and on
the GSI hybrid through the chain.

| Okutama, public paved roads | Opened Copernicus alone | GSI | GSI with the crossing fix |
|---|---|---|---|
| Roads that read 30% over 30 m on the tiles | 550 (1,065 places) | 226 (382) | 202 (340) |
| Roads that store a 60 m section of 30% or more | 234 | 32 | 31 |
| of 20% or more | 659 | 408 | 363 |
| Edges storing such a section of 30%, by length | 165.6 km, 26.8% | 27.5 km, 4.5% | 27.2 km, 4.6% |
| of 20% | 348.2 km, 56.3% | 200.7 km, 32.5% | 185.9 km, 31.6% |
| Edges with a weighted grade of 10% or more | 140.4 km, 22.7% | 100.7 km, 16.3% | 92.1 km, 15.7% |
| False-step roads (terrain scan) | not counted | – | 8 |

The same was done for **Shimanto**, the 0.3 degree box of Shikoku with the
most false-step roads on GSI in the x6 scan (14; 132.7 to 133.0 E, 33.2 to
33.5 N, the upper Shimanto valley, cut from Geofabrik's Shikoku extract):

| Shimanto, public paved roads (5,567) | Opened Copernicus alone | GSI | GSI with the crossing fix |
|---|---|---|---|
| Roads that read 30% over 30 m on the tiles | 1,815 (3,894 places) | 1,331 (2,458) | 1,297 (2,381) |
| Roads that store a 60 m section of 30% or more | 900 | 332 | 326 |
| of 20% or more | 2,120 | 1,817 | 1,769 |
| Edges storing such a section of 30%, by length | 745.8 km, 31.7% | 258.6 km, 11.0% | 250.0 km, 10.8% |
| of 20% | 1,471.1 km, 62.5% | 1,211.5 km, 51.5% | 1,181.2 km, 51.2% |
| Edges with a weighted grade of 10% or more | 462.2 km, 19.6% | 416.2 km, 17.7% | 408.2 km, 17.7% |
| False-step roads (terrain scan) | not counted | – | 14 |

- **Opened Copernicus is far worse in both boxes.** In Okutama 215 roads
  store 30% on it and not on GSI, 13 the other way round, 19 on both; in
  Shimanto 704, 136 and 196. A road's steepest stored section is 5 points
  or more steeper on opened Copernicus for 656 roads in Okutama and 1,599 in
  Shimanto, and on GSI for 268 and 1,097. No public paved road has 30% over
  60 m, so this needs no referee.
- **GSI is not clean.** In Shimanto 332 roads, one in seventeen, still store
  30%, and 136 of them do so only on GSI. Japan's steep valleys read badly
  on any one arc-second model; GSI reads them less badly.
- **It is the terrain, not the crossing fix:** GSI without the fix already
  stores 30% on 32 and 332 roads. The fix takes the 20% counts from 408 to
  363 and from 1,817 to 1,769.
- **The gate, each on its own heights, report only:**

  | | Okutama, opened alone | Okutama, GSI | Shimanto, opened alone | Shimanto, GSI |
  |---|---|---|---|---|
  | Routes, median / longest against ungraded | 8, 0.0% / +4.2% | 8, 0.0% / +11.7% | 8, +12.0% / +30.9% | 8, +20.2% / +50.4% |
  | 6%+ share of the routes | 72% | 67% | 78% | 79% |
  | Hill legs that change with `use_hills` | 3 of 4 | 2 of 4 | 4 of 4 | 4 of 4 |
  | Median climb the hill-avoiding route saves | -55 m | 474 m | 307 m | 583 m |
  | Climb of the direct routes | 4,974 m | 6,465 m | 6,871 m | 9,379 m |

  **GSI's routes are longer.** It reads 30 to 37% more climb on its direct
  routes, as the lidar models of other countries do against opened
  Copernicus, and the profiles go further around it: in Shimanto one Road
  leg across the box is 50% longer with GSI and 12% longer on opened
  Copernicus. Whether that detour is right is not known; the legs are
  arbitrary points across ridges, and nothing here referees the two.
- **Limits:** two boxes, in Kanto and Shikoku; Kyushu and the Kii peninsula,
  where x6 found as many false steps, were not sampled. An edge counts whole when one 60 m section
  of it is steep, as in the gate. The opened graph was built with
  `build_graph.py --sample --all-bridges` by hand: by its code the
  crossings stage stops when no terrain source gave a sample posts, so the
  chain cannot rehearse it (not tried). The road counts with the crossing
  fix are over 1,789 roads; the others lie wholly on stretches it grades
  from their ends.

The same measure would say how the graph does wherever opened Copernicus is
all there is in the mountains. The terrain scan cannot: it has never looked
at a road that no terrain source lies under.

## The references on every sample

What each rule would take on the roads after the crossings stage, from the
same profiles (`road_steps.py find`): stretches, their length, hidden climb,
and how many have a line steeper than 6%.

| Sample | Roads that read 30% | `line:600` | `line:600:0.06` | `opened:300` | `wide:600` |
|---|---|---|---|---|---|
| Okutama (GSI) | 202 | 51, 7.0 km, 314 m, 23 | 18, 2.9 km, 12 m, 0 | 166, 9.1 km, 1,699 m, 145 | 294, 26.8 km, 3,468 m, 273 |
| Central Tokyo (GSI) | 0 | 0 | 0 | 0 | 0 |
| Valle San Lorenzo | 14 | 5, 1.1 km, 12 m, 0 | 5, 1.1 km, 12 m, 0 | 12, 1.0 km, 257 m, 11 | 14, 1.9 km, 196 m, 11 |
| Limousin | 0 | 0 | 0 | 0 | 0 |
| Albacete hills | 0 | 0 | 0 | 0 | 0 |
| Lisbon | 12 | 0 | 0 | 5, 230 m, 57 m, 5 | 9, 965 m, 154 m, 9 |
| San Francisco | 9 | 0 | 0 | 3, 125 m, 34 m, 3 | 2, 225 m, 36 m, 2 |
| Pittsburgh | 5 | 0 | 0 | 2, 70 m, 8 m, 1 | 2, 90 m, 8 m, 1 |

- **`opened`** takes a step on Copernicus's word alone, so nearly every
  stretch it takes climbs: 145 of 166 west of Tokyo. It also misses what it
  should take: over the TF-28's slot opened Copernicus reads 20.2%, and
  over 29 of the 34 stretches with a plausible line west of Tokyo it reads
  20 to 75%. Requiring both references takes 6 stretches there and none on
  Tenerife.
- **`line:600:0.06`** is the form that hides nothing (12 m on each of the
  two samples it acts on) and still takes the whole TF-28.

## Where the rule fails or flattens something real

- It does not fix a one-sided step, which is what GSI's false steps are.
- With a line of up to 20% it stores real climbs of 6 to 18% at 3%: 3.4 km
  west of Tokyo.
- It hides a hollow from the grades, not from the heights: a route's climb
  and its elevation profile still read the slot.
- A road that ends inside a hollow (a dead end, or a junction the road does
  not continue through) has no second end to draw the line to and is left.
- A real road that drops 30% into a valley and climbs 30% out within the cap
  would be joined and flattened. None was found on these samples; with a
  1,000 m cap the chance grows.

## What was not done

- **A planet count.** How many of x7's 133 false-step roads are dips with a
  plausible line is not known. On these samples: all of Tenerife's, one of
  eight west of Tokyo.
- **The rule at planet size.** It reads the whole rewritten road file in one
  process, which a sample allows. A planet needs the crossings stage's
  blocks, and the stage's marker does not yet know the setting: a rehearsal
  that changes the rule on an existing root has to delete the markers of the
  crossings stage and what follows it.
- **Other step fixes.** Smoothing the terrain under the road was rejected
  for crossings on 2026-11-27 and is outside this experiment; so is a change
  to Valhalla's sampling.
- **A referee for GSI's longer routes.** Section 6 shows what each graph
  stores, not which detour is right. A ridden route with a recorded climb
  across one of those passes would say.
- **Stored grades by source on a planet.** How many public paved edges of
  x7 store 30% or more, inside and outside the terrain sources' areas, is
  not counted; the scan's 133 roads are only those beside a hollow of a
  terrain source.

## How the samples were run

```sh
# as it is
map-platform/routing/builder/rehearse.sh --root /abs/scratch/okutama --city Okutama --radius 400 \
  --terrain usgs-3dep-13,nrcan-mrdem-30,sonny-dtm-europe-1s-v25,linz-nz-lidar-1m-dem,cedd-hk-lidar-dtm-2020,gsi-japan-dem5a-dem10b-20261127
# with the rule, on the same root: delete export/chain/{crossings,build-graded,qualify-graded,gate,terrain-scan}.json,
# build/planet-graded and crossings/, then
map-platform/routing/builder/rehearse.sh ... --road-steps line:600
```

- The rehearsals ran from scratch copies of this branch's tools with three
  changes that are not in the branch: GSI's `heldBack` removed (Okutama,
  Tokyo hills), `SONNY_DEFECTS` emptied (Valle San Lorenzo), and the samples
  `Okutama` and `Tokyo hills` added to `elevation-probes.json`. San
  Francisco was cut from Geofabrik's `norcal` extract, half the size of
  California's.
- GSI's and Sonny's files were fetched from the elevation bucket beforehand
  with an operator's token (`elevation_cache.py fetch-terrain --token-file`).
- Extracts: Kanto and Portugal of 2026-11-24, the others Geofabrik's latest
  on 2026-12-01. Valhalla and the map-platform image are the pinned ones.
- The scripts, every run's evidence, gate report, terrain scan, crossings
  record and the list of changed stretches are in the sessions' notes folder
  on Chris's Mac under `road-steps-20261201/`.
