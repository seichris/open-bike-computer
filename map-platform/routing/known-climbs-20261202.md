# Known climbs against the bicycle graph of 2026-12-01

Checked 2026-12-01 and 2026-12-02 against the dev Valhalla (`bicino-valhalla-dev-acceptance`, Valhalla 3.9.2, graph x8). Read-only: `/route`, `/trace_attributes` and `/locate` requests only, one at a time.

## Verdict

**Where the graph uses lidar, it matches the published climbs, and the two climbs on Canada's MRDEM-30 match as well. Where it uses filtered Copernicus, the climb from foot to top is usually right, but summits on narrow ridges are stored too low and the stored slopes are not believable.**

Two findings change which group a climb belongs to:

- **Italy is not lidar in x8.** Every edge of the Stelvio, Mortirolo and Zoncolan routes lies outside the Sonny source area the build used (measured against `sonny-europe-osm-20261127.geojson.gz`, same checksum as in the x8 result record). Those three climbs are filtered Copernicus.
- **Hawaii is not lidar in x8.** The build's terrain cell list has no cell for Haleakalā (N20W157). Japan is also Copernicus in x8: the GSI source is approved in the repository but is not in x8's source list, and the cells for Norikura and Fuji are not in the terrain cell list.

The statistics below cover every route with a published length and gain, except the three one-block streets (Filbert, 22nd, Canton; 60 m to 140 m long, covered under L4). That is 36 of the 44 routes, grouped by the elevation source named in the table and in the CSV's `elevation_source` column: 19 on lidar (10 Sonny, 5 USGS 3DEP, 4 LINZ), 2 on MRDEM-30 and 15 on filtered Copernicus. MRDEM-30 is counted on its own and not as lidar, because it is Natural Resources Canada's terrain model produced in part from Copernicus (its attribution in `elevation-sources.json` says so), although x8 uses it as it is, without the opening. The other 5 routes have no published length and gain to compare: the two Hong Kong roads (CEDD lidar), Chapman's Peak Drive and the two flat controls. Box Hill's published figure is Wikipedia's "steady climb" of 120 m over 2.5 km, so its gain and net climb are both taken as 120 m and its descent as 0 m.

| | Lidar (19 climbs) | MRDEM-30 (2 climbs: Cypress, Seymour) | Filtered Copernicus (15 climbs) |
|---|---|---|---|
| Stored climb, foot to top, against published | median absolute difference 1.1%, worst -8% and +10%, none beyond 15% | +2% and +1% | median absolute difference 3.1% (median -3%), two beyond 15% (Jebel Hafeet -16%, Signal Hill stored as a descent), Jebel Jais -14% |
| Stored total ascent against published | median +1%, worst +15% (Sa Calobra) | +5% and 0% | median +17%, 8 of 15 beyond +15%, Wuling +148% |
| Climb summed from the edge grades the router uses | median -4% (range -39% to +18%) | +1% and +3% | median +22% (range -25% to +99%) |
| Steepest stored slope on the route | median 20%; 3 too high (Sa Calobra 60%, Angliru 36%, Alpe d'Huez 32%) | 16% and 15% | 28% to 76% on every climb, median 48%, on roads whose published steepest 100 yards is 8% to 23% |
| Stored descent beyond the published descent | median 0.4 m per km | 1.9 and -0.5 m per km | median 15 m per km |
| Stretches stored dead flat for 240 m or more on a hill climb | none | none | on 12 of 15 climbs |

Every figure in this table can be recomputed from the CSV: `statistics_group` gives each route's group, the differences are `net_diff_pct`, `ascent_diff_pct` and `edge_sum_diff_pct`, the slope is `max_upward_grade`, the descent beyond published is (`graph_total_descent_m` - `published_descent_m`) / `graph_length_km`, and the flat stretches are `dead_flat_runs_m`.

The three worst lidar differences in foot-to-top climb are errors in the published figure, not in the graph: Wikipedia gives the Angliru 1,266 m (stored 1,264 m) and Baldwin Street 70 m (stored 71 m), and the Sa Calobra record starts at 77 m in a harbour.

Summit heights are the strongest evidence for the lidar areas. Stored against Wikipedia: Col du Galibier 2,641 m against 2,642 m, Angliru 1,573 m against 1,573 m, Hardknott Pass 393 m against 393 m, Koppenberg 78 m against 77 m, Muur 109 m against 110 m, Box Hill 121 m of climb against 120 m.

On filtered Copernicus the same check fails at the top of the climb: Stelvio Pass 2,808 m against 2,757 m, Mortirolo 1,810 m against 1,852 m, Haleakalā 2,955 m against 3,055 m, Wuling 3,172 m against 3,275 m.

Both flat controls are flat: Al Qudra cycle track (20.1 km, steepest stored slope 2%, 1 m of climb in the edge grades) and the Middenweg in the Beemster polder (6.6 km, 2%, 0 m).

For the two UAE climbs the owner rides: Jebel Hafeet is stored 114 m too low at the top and Jebel Jais 201 m too low (against PJAMM), both have stretches stored dead flat, and their steepest stored slopes are 60% and 48%. Hatta could not be pinned to a named road.

## What was measured

44 routes: 42 climbs or steep streets and 2 flat controls. For each one:

1. **Route.** `/route` with `costing: bicycle` from the foot to the top. Options `bicycle_type: Road`, `use_roads: 1`, `use_hills: 1` keep the router on the road and stop it avoiding the hill (Al Qudra used `use_roads: 0` to stay on the cycle track). Where a published GPS track existed (PJAMM), the route had to lie within about 100 m of it; if it did not, a point of the track was added as an intermediate stop until it did. Street names, length and the remaining deviation were checked per climb and are in `table.csv`.
2. **Stored data.** `/trace_attributes` with `shape_match: edge_walk` and `elevation_interval: 30` on the route shape. This returns the edges with their stored grades, and the stored elevation every 30 m along the route. `/height` returns null on this server, so the elevations come from the graph's edges, not from elevation tiles.
3. **Numbers.**
   - *Net climb*: stored elevation at the top minus at the foot.
   - *Total ascent*: the sum of every rise between consecutive 30 m samples.
   - *Climb from edge grades*: the sum of length x `weighted_grade` over edges with a positive `weighted_grade`. This is the number the bicycle cost model sees. It is not a plain average: Valhalla stores it in steps of 1.67%, limits it to -10% to +15%, weights steeper parts more, and holds tunnel and bridge edges to 3%. Walls steeper than 15% therefore read low by design.
   - *Steepest stored slope*: the largest `max_upward_grade` on the route. Observed values are whole percent up to 15 and then 16, 20, 24 ... 76, so above 15% it is a 4-point bucket.
   - *Steepest 90 m*: the largest rise across three consecutive 30 m samples, for comparison with PJAMM's steepest 100 yards.
4. **Flags.** Net climb or total ascent more than 15% from the published figure, or a stored slope the road cannot have.

Published figures are PJAMM Cycling's (length, gain, average gradient, start and end elevation, steepest 100 yards, GPS track), fetched per climb. Wikipedia figures were fetched for 18 climbs as a second source.

## Table

"Published" is PJAMM unless marked. Graph climb is given as net; total ascent. Difference is graph against published, net; total. Coordinates are the start of the steepest edge. Flags are explained in the next section.

| Climb | Region, elevation source | Published length / gain / average | Graph length / climb (net; total ascent) / average | Difference in climb (net; total) | Climb from edge grades | Steepest stored slope | Flag |
|---|---|---|---|---|---|---|---|
| Alpe d'Huez | France, Sonny lidar | 13.95 km / 1,080 m / 7.7% (PJAMM) | 14.47 km / 1,121 m; 1,168 m / 7.8% | +4%; +8% | 1,122 m | 32% on a 688 m edge at km 3.9 (45.0713, 6.0472); steepest 90 m 20% (published 100 yd 12%) | L1 |
| Mont Ventoux (Bédoin) | France, Sonny lidar | 21.21 km / 1,587 m / 7.5% (PJAMM) | 21.46 km / 1,585 m; 1,596 m / 7.4% | 0%; 0% | 1,558 m | 16% on a 1558 m edge at km 6.6 (44.1187, 5.2478); steepest 90 m 13% (published 100 yd 19%) |  |
| Col du Galibier (Valloire) | France, Sonny lidar | 17.41 km / 1,191 m / 6.8% (PJAMM) | 17.62 km / 1,216 m; 1,229 m / 6.9% | +2%; +3% | 1,145 m | 20% on a 428 m edge at km 16.1 (45.0686, 6.4091); steepest 90 m 14% (published 100 yd 13%) |  |
| Sa Calobra | Mallorca, Spain, Sonny lidar | 10.15 km / 654 m / 6.3% (PJAMM) | 10.20 km / 700 m; 752 m / 6.9% | +9%; +15% | 754 m | 60% on a 529 m edge at km 2.0 (39.8383, 2.7990); steepest 90 m 36% (published 100 yd 13%) | L2 |
| Alto de l'Angliru | Asturias, Spain, Sonny lidar | 12.41 km / 1,380 m / 11.2% (PJAMM) | 12.45 km / 1,264 m; 1,273 m / 10.2% | -8%; -8% | 1,178 m | 36% on a 1735 m edge at km 10.2 (43.2367, -5.9397); steepest 90 m 22% (published 100 yd 23%) | L3 |
| Teide (Puerto de la Cruz, TF-21) | Tenerife, Spain, Sonny lidar | 47.01 km / 2,429 m / 5.0% (PJAMM) | 46.89 km / 2,333 m; 2,421 m / 5.0% | 0%; 0% | 2,272 m | 20% on a 530 m edge at km 34.0 (28.3197, -16.5589); steepest 90 m 15% (published 100 yd 14%) |  |
| Koppenberg | Belgium, Sonny lidar | 0.66 km / 61 m / 9.3% (PJAMM) | 0.65 km / 59 m; 59 m / 9.1% | -3%; -3% | 50 m | 24% on a 368 m edge at km 0.1 (50.8121, 3.5747); steepest 90 m 20% (published 100 yd 18%) |  |
| Muur van Geraardsbergen | Belgium, Sonny lidar | 1.06 km / 91 m / 8.5% (PJAMM) | 1.13 km / 89 m; 90 m / 7.9% | -2%; -1% | 63 m | 16% on a 63 m edge at km 0.9 (50.7717, 3.8881); steepest 90 m 15% (published 100 yd 13%) |  |
| Hardknott Pass (east side) | England, Sonny lidar | 1.72 km / 173 m / 10.1% (PJAMM) | 1.70 km / 175 m; 176 m / 10.3% | 0%; +1% | 151 m | 24% on a 800 m edge at km 0.9 (54.4042, -3.1747); steepest 90 m 21% (published 100 yd 18%) | L4 |
| Box Hill (Zig Zag Road) | England, Sonny lidar | 2.5 km / 120 m / 4.8% (Wikipedia) | 2.45 km / 121 m; 121 m / 4.9% | +1%; +1% | 118 m | 8% on a 605 m edge at km 0.1 (51.2580, -0.3217); steepest 90 m 8% |  |
| Old La Honda Road | California, US, USGS 3DEP lidar | 5.31 km / 395 m / 7.5% (PJAMM) | 5.27 km / 399 m; 399 m / 7.6% | +1%; +1% | 393 m | 16% on a 251 m edge at km 2.4 (37.3868, -122.2481); steepest 90 m 12% (published 100 yd 10%) |  |
| Hawk Hill (Conzelman Rd) | California, US, USGS 3DEP lidar | 2.85 km / 164 m / 5.8% (PJAMM) | 2.85 km / 165 m; 169 m / 5.8% | +1%; +3% | 152 m | 14% on a 283 m edge at km 0.2 (37.8321, -122.4836); steepest 90 m 12% (published 100 yd 10%) |  |
| Mount Lemmon | Arizona, US, USGS 3DEP lidar | 46.32 km / 2,142 m / 4.2% (PJAMM) | 46.28 km / 1,945 m; 2,284 m / 4.2% | 0%; +7% | 2,537 m | 20% on a 2208 m edge at km 6.5 (32.3126, -110.7117); steepest 90 m 15% (published 100 yd 11%) |  |
| Mount Diablo (South Gate) | California, US, USGS 3DEP lidar | 16.95 km / 972 m / 5.7% (PJAMM) | 16.90 km / 968 m; 995 m / 5.7% | 0%; +2% | 1,009 m | 20% on a 219 m edge at km 16.7 (37.8808, -121.9170); steepest 90 m 16% (published 100 yd 16%) |  |
| Mount Diablo (North Gate) | California, US, USGS 3DEP lidar | 19.91 km / 1,138 m / 5.6% (PJAMM) | 19.84 km / 1,110 m; 1,137 m / 5.6% | 0%; 0% | 1,136 m | 20% on a 219 m edge at km 19.6 (37.8808, -121.9170); steepest 90 m 16% (published 100 yd 16%) |  |
| Filbert Street (Leavenworth to Hyde) (routed downhill, one-way) | San Francisco, US, USGS 3DEP lidar | 0.14 km / 25 m / 17.0% (PJAMM) | 0.14 km / 21 m; 21 m / 14.7% | -11%; -15% | 9 m | 24% on a 51 m edge at km 0.1 (37.8003, -122.4183); steepest 30 m 29% | L4 |
| 22nd Street (Church to Vicksburg) (routed downhill, one-way) | San Francisco, US, USGS 3DEP lidar | 0.06 km / 23 m / 37.1% (PJAMM) | 0.06 km / 16 m; 16 m / 25.8% | -30%; -30% | 6 m | 28% on a 62 m edge at km 0.0 (37.7548, -122.4287); steepest 30 m 26% | L4 |
| Canton Avenue | Pittsburgh, US, USGS 3DEP lidar | 0.11 km / 20 m / 17.8% (PJAMM) | 0.11 km / 18 m; 18 m / 16.2% | -10%; -10% | 8 m | 20% on a 40 m edge at km 0.0 (40.4093, -80.0301); steepest 90 m 19% (published 100 yd 18%) | L4 |
| Cypress Mountain | BC, Canada, MRDEM-30 | 10.53 km / 664 m / 6.3% (PJAMM) | 10.52 km / 678 m; 697 m / 6.4% | +2%; +5% | 672 m | 16% on a 223 m edge at km 9.1 (49.3642, -123.1909); steepest 90 m 15% (published 100 yd 8%) | M1 |
| Mount Seymour | BC, Canada, MRDEM-30 | 12.21 km / 888 m / 7.2% (PJAMM) | 12.13 km / 886 m; 888 m / 7.3% | +1%; 0% | 914 m | 15% on a 1205 m edge at km 4.0 (49.3431, -122.9555); steepest 90 m 14% (published 100 yd 16%) |  |
| Baldwin Street | Dunedin, NZ, LINZ lidar | 0.37 km / 66 m / 17.8% (PJAMM) | 0.37 km / 71 m; 71 m / 19.2% | +10%; +8% | 40 m | 36% on a 71 m edge at km 0.3 (-45.8500, 170.5353); steepest 90 m 33% (published 100 yd 20%) |  |
| Dyers Pass (Governors Bay) | Christchurch, NZ, LINZ lidar | 2.95 km / 304 m / 10.3% (PJAMM, track cut) | 3.01 km / 296 m; 296 m / 9.8% | -3%; -3% | 287 m | 20% on a 875 m edge at km 2.0 (-43.6128, 172.6477); steepest 90 m 14% |  |
| Dyers Pass (Christchurch) | Christchurch, NZ, LINZ lidar | 7.53 km / 393 m / 5.2% (PJAMM) | 7.49 km / 398 m; 403 m / 5.3% | +2%; +2% | 364 m | 14% on a 110 m edge at km 0.1 (-43.5701, 172.6238); steepest 90 m 13% (published 100 yd 11%) |  |
| Takaka Hill (west) | Tasman, NZ, LINZ lidar | 9.96 km / 694 m / 7.0% (PJAMM) | 9.94 km / 698 m; 701 m / 7.0% | +1%; +1% | 746 m | 24% on a 110 m edge at km 4.3 (-41.0333, 172.8451); steepest 90 m 17% (published 100 yd 12%) |  |
| The Peak (Garden Rd - Magazine Gap Rd - Peak Rd) | Hong Kong, CEDD lidar | top about 400 m (Wikipedia, indirect) | 5.42 km / 372 m; 405 m / 6.8% |  | 326 m | 20% on a 364 m edge at km 1.1 (22.2739, 114.1583); steepest 90 m 15% |  |
| Tai Mo Shan Road | Hong Kong, CEDD lidar | none found | 1.83 km / 223 m; 224 m / 12.2% |  | 201 m | 28% on a 125 m edge at km 1.4 (22.4100, 114.1156); steepest 90 m 21% |  |
| Middenweg, De Beemster polder (flat control) | Netherlands, Sonny lidar | flat (control) | 6.57 km / 0 m; 24 m / 0.0% |  | 0 m | 2% on a 402 m edge at km 1.9 (52.5356, 4.9052); steepest 90 m 1% |  |
| Passo dello Stelvio (Prato) | Italy, Copernicus, opened | 23.88 km / 1,820 m / 7.6% (PJAMM) | 23.77 km / 1,871 m; 2,134 m / 7.9% | +3%; +17% | 1,964 m | 56% on a 1844 m edge at km 21.5 (46.5331, 10.4613); steepest 90 m 41% (published 100 yd 15%) | C1 C3 |
| Passo del Mortirolo (Mazzo) | Italy, Copernicus, opened | 11.56 km / 1,273 m / 11.1% (PJAMM) | 11.82 km / 1,253 m; 1,324 m / 10.6% | -2%; +4% | 1,166 m | 40% on a 575 m edge at km 1.9 (46.2550, 10.2630); steepest 90 m 35% (published 100 yd 17%) | C2 C3 |
| Monte Zoncolan (Ovaro) | Italy, Copernicus, opened | 9.90 km / 1,149 m / 11.7% (PJAMM) | 9.87 km / 1,096 m; 1,185 m / 11.1% | -5%; +3% | 859 m | 52% on a 787 m edge at km 3.1 (46.4923, 12.8831); steepest 90 m 49% (published 100 yd 20%) | C2 C3 |
| Haleakalā | Hawaii, US, Copernicus, opened | 56.89 km / 3,069 m / 5.4% (PJAMM) | 56.88 km / 2,948 m; 3,149 m / 5.2% | -3%; +3% | 3,626 m | 28% on a 4380 m edge at km 46.3 (20.7529, -156.2292); steepest 90 m 25% (published 100 yd 13%) | C2 C3 |
| Jebel Jais | UAE, Copernicus, opened | 26.92 km / 1,374 m / 5.1% (PJAMM) | 26.94 km / 1,170 m; 1,813 m / 4.3% | -14%; +32% | 1,949 m | 48% on a 534 m edge at km 21.3 (25.9450, 56.1445); steepest 90 m 38% (published 100 yd 12%) | C2 C3 |
| Jebel Hafeet | UAE, Copernicus, opened | 11.43 km / 774 m / 6.6% (PJAMM) | 11.53 km / 629 m; 859 m / 5.5% | -16%; +11% | 809 m | 60% on a 1907 m edge at km 0.8 (24.1111, 55.7562); steepest 90 m 48% (published 100 yd 18%) | C2 C3 |
| Wuling (east, Taroko) | Taiwan, Copernicus, opened | 87.31 km / 3,426 m / 3.5% (PJAMM) | 87.55 km / 3,124 m; 8,512 m / 3.6% | +2%; +148% | 6,806 m | 76% on a 504 m edge at km 14.5 (24.1731, 121.5450); steepest 90 m 88% (published 100 yd 14%) | C4 C2 |
| Norikura (Echo Line) | Japan, Copernicus, opened | 19.67 km / 1,249 m / 6.4% (PJAMM) | 19.28 km / 1,218 m; 1,507 m / 6.3% | -2%; +21% | 1,626 m | 40% on a 131 m edge at km 13.3 (36.1190, 137.5741); steepest 90 m 38% (published 100 yd 15%) | C3 |
| Mt Fuji Subaru Line | Japan, Copernicus, opened | 24.22 km / 1,222 m / 5.0% (PJAMM) | 24.11 km / 1,222 m; 1,348 m / 5.1% | 0%; +10% | 1,495 m | 28% on a 2044 m edge at km 19.3 (35.3872, 138.6983); steepest 90 m 18% (published 100 yd 9%) | C3 |
| Alto de Letras | Colombia, Copernicus, opened | 80.32 km / 3,886 m / 4.0% (PJAMM) | 79.69 km / 3,192 m; 5,221 m / 4.0% | 0%; +34% | 5,367 m | 68% on a 3448 m edge at km 40.5 (5.1383, -75.1446); steepest 90 m 68% (published 100 yd 23%) | C3 |
| Alto de Las Palmas (Balsos) | Medellín, Colombia, Copernicus, opened | 8.95 km / 799 m / 9.0% (PJAMM) | 8.87 km / 770 m; 822 m / 8.7% | -4%; +3% | 699 m | 28% on a 89 m edge at km 1.9 (6.1853, -75.5541); steepest 90 m 26% (published 100 yd 18%) | C3 |
| Mt Hotham (Harrietville) | Victoria, Australia, Copernicus, opened | 28.53 km / 1,375 m / 4.5% (PJAMM) | 28.67 km / 1,222 m; 1,895 m / 4.3% | -4%; +38% | 1,937 m | 52% on a 1037 m edge at km 26.1 (-36.9851, 147.1180); steepest 90 m 50% (published 100 yd 13%) | C2 C3 |
| Mt Buffalo | Victoria, Australia, Copernicus, opened | 26.34 km / 1,307 m / 4.7% (PJAMM) | 26.32 km / 1,219 m; 1,738 m / 4.6% | -2%; +33% | 1,818 m | 52% on a 3838 m edge at km 3.3 (-36.7164, 146.8408); steepest 90 m 46% (published 100 yd 9%) | C3 |
| Signal Hill | Cape Town, South Africa, Copernicus, opened | 3.15 km / 122 m / 3.0% (PJAMM) | 3.16 km / -28 m; 134 m / -0.9% | -130%; +10% | 122 m | 32% on a 680 m edge at km 2.4 (-33.9213, 18.3985); steepest 90 m 23% (published 100 yd 12%) | C2 |
| Red Hill Road | Cape Town, South Africa, Copernicus, opened | 5.12 km / 250 m / 4.9% (PJAMM) | 5.12 km / 240 m; 292 m / 4.7% | -4%; +17% | 309 m | 44% on a 1092 m edge at km 2.2 (-34.1854, 18.4206); steepest 90 m 38% (published 100 yd 8%) | C3 |
| Chapman's Peak Drive (from Hout Bay) | Cape Town, South Africa, Copernicus, opened | high point about 160 m (memory, unverified) | 12.41 km / 1 m; 678 m / 0.0% |  | 532 m | 64% on a 221 m edge at km 7.0 (-34.0856, 18.3556); steepest 90 m 55% | C4 |
| Al Qudra cycle track (flat control) | Dubai, UAE, Copernicus, opened | flat (control) | 20.10 km / 31 m; 45 m / 0.1% |  | 1 m | 2% on a 52 m edge at km 1.1 (24.8157, 55.2335); steepest 90 m 2% |  |

## Flagged cases

### Filtered Copernicus

**C1. Stelvio Pass is stored 51 m too high (2,808 m against 2,757 m).** The stored profile reaches 2,757 m about 130 m before the pass and then climbs another 51 m, at up to 59% per 30 m, on a road that is nearly level there. The road across the saddle and the lanes around it are stored at 2,798 m to 2,810 m. Measured at the edge starts: the edge that begins 2.3 km before the pass is 430 m from the edge of the Sonny area (the Swiss border), and the last 450 m of the route are 210 m to 230 m from it. The build lifts the Copernicus posts to meet the lidar over 16 posts (about 340 m to 490 m here) at that edge. Reading: the lift overshoots at the pass. This is inferred, since the tiles could not be read. Other passes beside the edge of a lidar area would be expected to show the same.

**C2. Summits and roads on narrow ridges are stored too low.** The stored profile stops rising and runs at one exact height, sometimes for over a kilometre, while the real road keeps climbing.

| Climb | Stored at the top | Published at the top | Stored dead flat |
|---|---|---|---|
| Signal Hill | 181 m, after descending from 299 m | 339 m (PJAMM) | last 480 m at 181 m |
| Jebel Jais | 1,440 m | 1,641 m (PJAMM) | 1,440 m for 1.6 km of the last 1.9 km, 1,362 m for 1.4 km before it |
| Jebel Hafeet | 927 m | 1,041 m (PJAMM) | 840 m for 720 m, 893 m for 840 m |
| Wuling | 3,172 m | 3,275 m (Wikipedia) | 3,184 m for 240 m near the top |
| Haleakalā | 2,955 m | 3,055 m (Wikipedia), 3,045 m (PJAMM) | 2,955 m for the last 750 m, 2,751 m for 1.4 km |
| Monte Zoncolan | 1,627 m, climb 1,096 m | climb 1,210 m (Wikipedia), 1,149 m (PJAMM) | 1,448 m for 930 m, where PJAMM's track climbs about 115 m |
| Mt Hotham | 1,733 m | 1,787 m (PJAMM) | 17 runs, 8.2 km in all |
| Mortirolo | 1,810 m | 1,852 m (Wikipedia) | 1,806 m for 480 m just below the pass |

Reading: this is what a 400 m morphological opening does to ground narrower than 800 m. Inferred from the shape of the profiles and the build method; no lidar or MRDEM-30 hill climb shows a flat run. Signal Hill is the extreme case: the ridge is gone and the road up it is stored as a descent. Las Palmas (-32 m), Norikura (-27 m) and Mt Buffalo (-27 m) are low at the top by less.

**C3. Mountain roads are stored as a staircase.** Between the flat runs the profile jumps. Jebel Hafeet climbs 34 m in its first 1.4 km of mountain road, then 79 m in 240 m, then goes flat again; PJAMM's track climbs at about 7% to 9% throughout. This gives stored slopes of 28% to 68% (Letras 68%, Hafeet 60%, Stelvio 56%, Zoncolan 52%, Hotham 52%, Buffalo 52%, Jais 48%, Red Hill 44%, Norikura 40%, Mortirolo 40%), false descent on roads that only climb (Jebel Jais 643 m stored against 8 m published), and total ascent 10% to 38% too high on ten of the fifteen. The climb from the edge grades is 20% to 42% above the published gain on Jais, Norikura, Fuji, Letras, Hotham, Buffalo and Red Hill, so the router sees these roads as harder than they are. Net climb survives because the errors cancel.

**C4. Gorge and cliff roads are stored as terrain the road does not follow.** Wuling's lower part runs through Taroko Gorge on a ledge and through tunnels (11.2 km of the route is tunnel or bridge). Stored total ascent is 8,512 m against 3,426 m, with a 76% edge at km 14.5 where the stored height falls 112 m and climbs back 73 m within 750 m. Chapman's Peak Drive is stored swinging between 97 m and 198 m, 678 m of ascent on a 12.4 km road, with a 64% edge. Reading: the 30 m surface sees the gorge floor and the cliff, not the road. Copernicus is the surface here, but a road in a gorge would be hard for any 30 m grid.

### Lidar

**L1. Hairpins give single steep steps. Alpe d'Huez stores 32% at km 3.9; the real maximum is 13% (Wikipedia).** The edge has two 8 m rises within 30 m, and the steepest 90 m is 20% against 12% published. Reading: 30 m posts cannot resolve a road bench on a steep slope, so the sample lands on the bank above or below. Total climb is unaffected (net +4%).

**L2. Sa Calobra stores 60% at km 2.0.** The profile spikes 24 m in 30 m and drops back, just before a 28 m tunnel at km 2.5. Reading: the terrain model holds the rock the road passes through. Separately, the stored top is 718 m and PJAMM's track also ends at 718 m, while Wikipedia gives the pass 682 m. I could not settle which is right.

**L3. Angliru stores 36% on its steepest edge; the published maximum is 23.6%.** The steepest 90 m is right (22% against 23% published) and it is the right part of the climb. Only the single-interval maximum is high, by one or two buckets.

**L4. Very short walls read slightly low.** Filbert Street stores 24% (published maximum 31.5%, Wikipedia), 22nd Street 28%, Hardknott Pass 24% (signed 33%, though PJAMM's steepest 100 yards is 18% and the stored 90 m is 21%), Canton Avenue 20% (its 37% holds for 6.4 m). Baldwin Street is right: 36% stored (the 32% to 36% bucket) against 35%, and 33% over the top 90 m. Reading: a slope that lasts 10 m to 50 m is averaged by 30 m posts. No effect on totals.

### MRDEM-30

**M1. Cypress Mountain shows the hairpin steps of L1 in milder form.** Its steepest 90 m is stored at 15% against 8% published, and its steepest edge at 16%. Total climb is unaffected (net +2%). Mount Seymour shows nothing unusual (steepest 90 m 14% against 16% published).

## Second source: Wikipedia

| Climb | Wikipedia | Graph |
|---|---|---|
| Alpe d'Huez | 13.8 km, 8.1%, maximum 13%, summit 1,860 m | 14.47 km (PJAMM's start and finish), 7.8%, top 1,839 m, steepest stored 32% |
| Mont Ventoux (Bédoin) | 21.8 km, 1,617 m, 7.43% | 21.46 km, 1,585 m, 7.4% |
| Col du Galibier (Valloire) | 18.1 km, 1,245 m, 6.9%, pass 2,642 m | 17.62 km (PJAMM starts higher), 1,216 m, 6.9%, top 2,641 m |
| Alto de l'Angliru | 12.5 km, 1,266 m, 10.13%, maximum 23.6%, top 1,573 m | 12.45 km, 1,264 m, 10.2%, steepest 90 m 22%, top 1,573 m |
| Mortirolo (Mazzo) | 12.4 km, 1,300 m, 10.5%, maximum 18%, pass 1,852 m | 11.82 km, 1,253 m, 10.6%, steepest stored 40%, top 1,810 m |
| Monte Zoncolan (Ovaro) | 10.1 km, 1,210 m, 11.9%, maximum 22% | 9.87 km, 1,096 m (-9%), 11.1%, steepest stored 52% |
| Stelvio Pass | pass 2,757 m | top 2,808 m |
| Muur van Geraardsbergen | 1,075 m long, from 18 m to 110 m, 9.3% | 1.13 km, from 20 m to 109 m, 7.9% |
| Koppenberg | hill 77 m, maximum 22% | top 78 m, steepest stored 24% (the 20% to 24% bucket) |
| Hardknott Pass | pass 393 m, maximum 33% | top 393 m, steepest stored 24% |
| Box Hill, Zig Zag Road | 120 m over 2.5 km | 121 m over 2.45 km |
| Baldwin Street | 350 m, from 30 m to 100 m, maximum 35% | 370 m, from 33 m to 104 m, steepest stored 36% |
| Filbert Street | maximum 31.5% | steepest stored 24%, steepest 30 m 29% |
| Canton Avenue | 37% for 6.4 m, hill about 65 m long | steepest stored 20% on a 40 m edge, steepest 30 m 28% |
| Haleakalā | summit 3,055 m | road end 2,955 m |
| Wuling | 3,275 m | 3,172 m |
| Sa Calobra | pass 682 m | top 718 m (PJAMM 718 m), unresolved |
| Jebel Hafeet | road 11.7 km "rising 1,200 m" | 11.53 km, 629 m. Wikipedia's figure does not fit PJAMM's 774 m of gain and reads like a summit height, so PJAMM was used |

## Measured, inferred, unverified, not checked

**Measured**

- Every graph number in the tables: lengths, stored elevations, stored grades and slopes, flat runs, edge positions.
- That each route follows the named road: street names along the route, and distance from PJAMM's track (within 62 m everywhere except Wuling, where new tunnels leave the old gorge road by up to 305 m, and Norikura, 84 m).
- Which climbs lie inside the Sonny and LINZ source areas, and the Stelvio's distance to the Sonny edge.
- Which 1-degree cells have a terrain model (lidar or MRDEM-30) in x8 (from the build's terrain cell list).

**Inferred**

- The causes. That the flat runs and low summits come from the 400 m opening, that the Stelvio's extra 51 m comes from the lift at the lidar edge, and that the hairpin steps (lidar and MRDEM-30) and the rock-gate spike come from 30 m post spacing. The server has no elevation tiles, so none of this was checked against the tiles themselves.
- That Jebel Jais and Jebel Hafeet are too low by the amounts shown. This rests on PJAMM's end elevations plus the flat runs. No second source gives the height of either road's end.

**Published figures that are unverified or doubtful**

- PJAMM is one site's own measurement, and its elevation method is not stated. It is wrong against Wikipedia at the Angliru (top 146 m too high), Galibier (31 m too low), Hardknott (23 m too high) and Wuling (153 m too low). Its 22nd Street figure (37% average) is not credible. Its lengths run up to 4% short on hairpin roads (Alpe d'Huez), because its tracks cut the corners.
- From memory, not fetched: Chapman's Peak Drive high point about 160 m; 22nd Street 31.5%.
- The Peak's 400 m is indirect: Wikipedia gives Victoria Peak 552 m and "about 150 m" of climb from Victoria Gap. Stored top: 396 m.
- No published figure found for Tai Mo Shan Road (stored: 1.83 km, 223 m, 12.2%, steepest 28%).

**Not checked**

- Whether any of these errors changes a route the router picks. Only the stored data was compared.
- Hatta: the roads at the dam have no names in the graph, so the race finish could not be pinned. The steepest edge within 150 m of the dam stores 12% over 108 m.
- Teide from Los Cristianos: the router would not follow PJAMM's track without loops, so it is left out. Teide from Puerto de la Cruz is in the table.
- Dyers Pass from Governors Bay is cut at the pass. PJAMM's climb continues on a service track to a transmitter, which the router replaced with a footpath.
- Filbert and 22nd Street are one-way downhill and were routed downhill.
- Climbfinder was not used: its robots.txt bars AI agents. Wikipedia rate-limited the first attempt; a second, slower one a day later got 16 more articles.
- Production was not touched. The dev server serves the same x8 graph.

## Files

[known-climbs-20261202.csv](known-climbs-20261202.csv) has one row per route with every number, the steepest
edge's way id and coordinates, the through points used and the deviation from the published track. Its
`statistics_group` column gives the group each route is counted in for the summary statistics (blank: not
counted). The raw `/route` and `/trace_attributes` output and the scripts were not kept in the repository.
