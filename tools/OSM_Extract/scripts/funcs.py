from shapely import (
    GeometryCollection,
    LineString,
    LinearRing,
    MultiLineString,
    MultiPolygon,
    Point,
    Polygon,
    geometry,
    intersection,
    set_precision,
)
import shapely
from shapely.errors import GEOSException
from shapely.ops import unary_union
from shapely.strtree import STRtree
import PIL.ImageDraw as ImageDraw
import PIL.Image as Image
import math
import numpy as np

from label_pipeline import extract_join_metadata, extract_label_tags

IMG_WIDTH, IMG_HEIGHT = pow( 2, 12), pow( 2, 12) # 4096 x 4096
BACKGROUND_COLOR = 0xDDDDDD
# A source area keeps one piece per part that clipping leaves in a 4 km block.
# Keep this source bound below the separate per-block guard.
MAX_GENERIC_POLYGON_PIECES_PER_SOURCE = 4096
MAX_GENERIC_POLYGON_PIECES_PER_BLOCK = 32768
# The reader projects one whole area at a time, so its workspace follows the
# largest ring. Areas above this are halved.
MAX_AREA_POINTS = 8192
# An outline that crosses itself more often than this is not worth repairing.
MAX_REPAIRED_CROSSINGS = 256
MAX_GEOMETRY_DROP_SAMPLES = 8
_FMB_COORDINATE_GRID_SIZE = 1.0


WATER_AREA_TYPE = "natural.water"
WATER_USE_AREA_TYPES = frozenset(
    {
        "amenity.public_bath",
        "leisure.bathing_place",
        "leisure.fishing",
        "leisure.marina",
        "leisure.swimming_area",
    }
)
# How land is protected, not what is there.
DESIGNATION_AREA_TYPES = frozenset({"leisure.nature_reserve"})


class GenericGeometryError(ValueError):
    code = "generic_geometry_invalid"


class GenericGeometryLimitError(GenericGeometryError):
    code = "generic_geometry_amplification_limit"


class _PolygonBlockLimitError(GenericGeometryLimitError):
    pass

PI = 3.14159265358979323846264338327950288
def DEG2RAD(a): return ((a) / (180 / PI))
def RAD2DEG(a): return ((a) * (180 / PI))
EARTH_RADIUS = 6378137
def lat2y( lat): return round( math.log( math.tan( DEG2RAD(lat) / 2 + PI/4 )) * EARTH_RADIUS)
def lon2x( lon): return round( DEG2RAD(lon) * EARTH_RADIUS)


def parse_tags(tags_str):
    """ Extract the tags as dict
    """
    res = dict()
    if not isinstance(tags_str, str) or not tags_str:
        return res

    tags = tags_str.split('","')
    for tag in tags:
        tag = tag.replace('"','')
        parts = tag.split('=>', 1)
        if len(parts) != 2 or not parts[0]:
            continue
        res[parts[0]] = parts[1]
    return res


def _record_geometry_drop(diagnostics, code, *, sample=None):
    if diagnostics is None:
        return
    diagnostics["droppedGeometryCount"] = diagnostics.get("droppedGeometryCount", 0) + 1
    dropped_by_code = diagnostics.setdefault("droppedByCode", {})
    dropped_by_code[code] = dropped_by_code.get(code, 0) + 1
    if sample is not None:
        samples = diagnostics.setdefault("droppedGeometrySamples", [])
        if len(samples) < MAX_GEOMETRY_DROP_SAMPLES:
            samples.append(sample)


def _ring_area(coordinates):
    # Relative to the first point: products of whole map coordinates round the
    # area of a small ring to nothing.
    origin_x, origin_y = coordinates[0]
    local = [(x - origin_x, y - origin_y) for x, y in coordinates]
    return sum(
        first[0] * second[1] - second[0] * first[1]
        for first, second in zip(local, local[1:])
    ) / 2.0


def _canonical_ring(raw_coordinates, *, clockwise):
    if not isinstance(raw_coordinates, (list, tuple)):
        raise GenericGeometryError("polygon ring is not an array")

    coordinates = []
    for raw_coordinate in raw_coordinates:
        if not isinstance(raw_coordinate, (list, tuple)) or len(raw_coordinate) < 2:
            raise GenericGeometryError("polygon coordinate is not an x/y pair")
        x, y = raw_coordinate[0], raw_coordinate[1]
        if (
            isinstance(x, bool)
            or isinstance(y, bool)
            or not isinstance(x, (int, float))
            or not isinstance(y, (int, float))
            or not math.isfinite(x)
            or not math.isfinite(y)
        ):
            raise GenericGeometryError("polygon coordinate is not finite")
        coordinate = (float(x), float(y))
        if not coordinates or coordinate != coordinates[-1]:
            coordinates.append(coordinate)

    if coordinates and coordinates[0] == coordinates[-1]:
        coordinates.pop()
    if len(coordinates) < 3 or len(set(coordinates)) < 3:
        raise GenericGeometryError("polygon ring has fewer than three distinct coordinates")

    coordinates.append(coordinates[0])
    area = _ring_area(coordinates)
    if not math.isfinite(area) or area == 0:
        raise GenericGeometryError("polygon ring has zero or non-finite area")
    if (area < 0) != clockwise:
        open_coordinates = list(reversed(coordinates[:-1]))
    else:
        open_coordinates = coordinates[:-1]

    start = min(range(len(open_coordinates)), key=open_coordinates.__getitem__)
    canonical = open_coordinates[start:] + open_coordinates[:start]
    canonical.append(canonical[0])
    return canonical


def _canonical_polygon(raw_component):
    if not isinstance(raw_component, (list, tuple)) or not raw_component:
        raise GenericGeometryError("polygon has no exterior ring")
    exterior = _canonical_ring(raw_component[0], clockwise=False)
    interiors = [
        _canonical_ring(raw_ring, clockwise=True)
        for raw_ring in raw_component[1:]
    ]
    interiors.sort(key=lambda ring: tuple(ring))
    polygon = Polygon(exterior, interiors)
    if polygon.is_empty or not polygon.is_valid or polygon.area <= 0:
        raise GenericGeometryError("polygon rings do not form a valid area")
    return polygon


def _polygon_sort_key(polygon):
    return (
        tuple(polygon.bounds),
        polygon.area,
        tuple(polygon.exterior.coords),
        tuple(tuple(interior.coords) for interior in polygon.interiors),
    )


def _canonicalize_shapely_polygon(polygon):
    return _canonical_polygon(
        [
            list(polygon.exterior.coords),
            *[list(interior.coords) for interior in polygon.interiors],
        ]
    )


def _repaired_polygons(raw_component):
    """Return the valid areas of a polygon whose rings cross or touch themselves.

    One bad point in the outline of a lake is no reason to leave out the lake.
    Each ring is repaired on its own and the holes are cut out afterwards, so
    a hole that sticks out of the area never adds to it.
    """
    def ring_area(raw_ring):
        ring = np.asarray(_canonical_ring(raw_ring, clockwise=False))
        edges = shapely.linestrings(np.stack([ring[:-1], ring[1:]], axis=1))
        crossings = STRtree(edges).query(edges, predicate="crosses").shape[1] // 2
        if crossings > MAX_REPAIRED_CROSSINGS:
            raise GenericGeometryError("polygon ring crosses itself too often")
        return unary_union(_polygonal_parts(shapely.make_valid(Polygon(ring))))

    area = ring_area(raw_component[0])
    holes = []
    for raw_ring in raw_component[1:]:
        try:
            holes.append(ring_area(raw_ring))
        except GenericGeometryError:
            continue  # a hole without any area
    area = area.difference(unary_union(holes))
    parts = []
    for part in _polygonal_parts(area):
        try:
            parts.append(_canonicalize_shapely_polygon(part))
        except GenericGeometryError:
            continue  # a leftover too thin to be an area
    if not 0 < len(parts) <= MAX_REPAIRED_CROSSINGS:
        raise GenericGeometryError("polygon rings do not form a valid area")
    return parts


def get_geoms(osm_geom, geometry_diagnostics=None, repair_areas=False):
    """ Converts the geometry or multigeometry to a list of simple geometries (LineString, Polygon)
    """
    def polygons(component):
        try:
            return [_canonical_polygon(component)]
        except GenericGeometryError:
            if not repair_areas or not component:
                raise
            return _repaired_polygons(component)

    geoms = []
    if not isinstance(osm_geom, dict):
        _record_geometry_drop(geometry_diagnostics, "geometry_not_object")
        return geoms
    geom_type = osm_geom.get('type')
    if geom_type == 'LineString':
        geoms.append( LineString( osm_geom['coordinates']))
    elif geom_type == 'Polygon':
        components = [osm_geom.get('coordinates')]
        for component in components:
            try:
                geoms.extend(polygons(component))
            except (GEOSException, TypeError, ValueError):
                _record_geometry_drop(geometry_diagnostics, "invalid_polygon_component")
    elif geom_type == 'MultiLineString':
        for g in osm_geom['coordinates']:
            geoms.append( LineString( g))
    elif geom_type == 'MultiPolygon':
        components = osm_geom.get('coordinates')
        if not isinstance(components, (list, tuple)):
            _record_geometry_drop(geometry_diagnostics, "invalid_multipolygon")
            return geoms
        for component in components:
            try:
                geoms.extend(polygons(component))
            except (GEOSException, TypeError, ValueError):
                _record_geometry_drop(geometry_diagnostics, "invalid_polygon_component")
        geoms.sort(key=_polygon_sort_key)
    else:
        _record_geometry_drop(geometry_diagnostics, "unsupported_geometry_type")
    # elif geom_type == 'GeometryCollection': # TODO
    #     return []    
    # else: print("ERROR: unknow geometry type:", geom_type)
    return geoms

def _ground_type(feature_type, properties, feature_types):
    """Prefer the tag that says what is there over how it is used or protected.

    A fishing pond is still a water surface, and a wood that is a nature
    reserve is still a wood.
    """
    def mapped(key):
        value = properties.get(key)
        return value and value in (feature_types.get(key) or ())

    if feature_type is None or feature_type.startswith('building.'):
        return feature_type
    if properties.get('natural') == 'water' and mapped('natural'):
        return WATER_AREA_TYPE
    if feature_type in DESIGNATION_AREA_TYPES:
        for key in ('natural', 'landuse'):
            if mapped(key):
                return f"{key}.{properties[key]}"
    return feature_type


def process_features(
    features,
    conf,
    label_diagnostics=None,
    geometry_diagnostics=None,
):
    """ Extract the features based in the definitions in conf: which features to extract and which tags
    """
    extracted = []
    total = len(features)
    done = 0
    for feature_index, feature in enumerate(features):
        properties = feature['properties']
        if 'other_tags' in feature['properties']:
            tags = parse_tags( feature['properties']['other_tags'] )
        else: tags = dict()

        label_tags = extract_label_tags(properties, tags, diagnostics=label_diagnostics)
        label_join = extract_join_metadata(properties, tags)
        building_tags = {
            key: tags[key]
            for key in (
                'building', 'building:part', 'height', 'min_height',
                'building:levels', 'building:min_level', 'roof:height',
                'roof:levels',
            )
            if key in tags
        }
        
        # some features are defined just by a tag in "other_Tags", like railway
        # we add them to the properties
        if 'tags' in conf: 
            for tag in conf['tags']:
                if tag in tags: 
                    properties[tag] = tags[tag]

        feature_type = None
        feature_type_tags = []
        z_order = properties['z_order'] if 'z_order' in properties else None
        for conf_feat_type in conf['feature_types']:
            if conf_feat_type in properties:
                feat_subtype = properties[ conf_feat_type ]
                filter_by_subtype = (len( conf['feature_types'][conf_feat_type]) > 0) 
                if filter_by_subtype and not feat_subtype in conf['feature_types'][conf_feat_type]: continue
                feature_type = conf_feat_type + '.' + feat_subtype
                if isinstance( conf['feature_types'][conf_feat_type], list): break # no tags to check, we are done
                conf_feature_tags = conf['feature_types'][conf_feat_type][feat_subtype]
                for feat_subtype_tag in conf_feature_tags:
                    if feat_subtype_tag in tags:
                        feature_type_tags.append( feat_subtype_tag + '.' + tags[feat_subtype_tag])
                break

        feature_type = _ground_type(feature_type, properties, conf['feature_types'])

        if not feature_type: 
            done += 1
            continue
        # geom can be one or several lines or polygons
        # Buildings have their own strict geometry rules.
        geoms = get_geoms(
            feature['geometry'], geometry_diagnostics=geometry_diagnostics,
            repair_areas=not building_tags and not feature_type.startswith('building.'),
        )
        id = properties['osm_way_id'] if 'osm_way_id' in properties else \
            properties['osm_id'] if 'osm_id' in properties else ''
        osm_key = (
            'w' + str(properties['osm_way_id'])
            if properties.get('osm_way_id') not in (None, '')
            else 'r' + str(properties['osm_id'])
            if properties.get('osm_id') not in (None, '')
            else ''
        )
        source_geometry_key = osm_key or str(id) or f"feature-{feature_index}"
        for geom_index, geom in enumerate(geoms):
            if not geom.is_valid or geom.is_empty:
                _record_geometry_drop(geometry_diagnostics, "invalid_simple_geometry")
                continue
            if (label_diagnostics is not None and label_tags and
                    feature['geometry']['type'] in ('LineString', 'MultiLineString')):
                label_diagnostics['namedRoadsPreserved'] = \
                    label_diagnostics.get('namedRoadsPreserved', 0) + 1
            extracted.append({
                'id': id, # for testing/debugging
                'type': feature_type,
                'geom_type': 'line' if feature['geometry']['type'] in ('LineString','MultiLineString') else 'polygon',
                'tags':  feature_type_tags,
                'label_tags': label_tags,
                'label_join': label_join,
                'building_tags': building_tags,
                'osm_key': osm_key,
                '_source_geometry_key': source_geometry_key,
                '_source_geometry_component': geom_index,
                'z_order': z_order,
                'geom': geom
                })
        done += 1
        print("  Step 3/5 Extract. {:.0%}  ".format(done/total), end='\r')
    
    # print report
    feat_found = set()
    for ext in extracted:
        feat_found.add( ext["type"])
    print("Feature types extracted:")
    for ft in sorted(feat_found):
        print(ft)
    return extracted


def style_features( features, styles):
    """Apply styles (color,width) to the features based in the definitions in styles
    """
    styled_features = []
    for feat in features:
        feature_type = feat['type']
        feature_type_group = feat['type'].split('.')[0]
        feature_color = '0xF972' # default pink
        feature_width = None   # default
        feature_maxzoom = ''   # default
        found = False
        conf_styles = styles['lines'] if feat['geom_type'] == 'line' else styles['polygons']
        for style_item in conf_styles:
            if feature_type in style_item['features'] or feature_type_group in style_item['features']:
                if 'color' in style_item: feature_color = styles["colors"][ style_item['color']]
                if 'width' in style_item: feature_width = style_item['width']
                if 'maxzoom' in style_item: feature_maxzoom = style_item['maxzoom']
                found = True
                break # keep first match
        if not found: 
            print("Not mapped: ", feature_type, feature_type_group)
        styled = dict(feat)
        styled.update({
            'type': feature_type,
            'color': feature_color,
            'width': feature_width,
            'maxzoom': feature_maxzoom,
        })
        styled_features.append(styled)
    return styled_features


def order_areas_for_drawing(polygons):
    """Put larger areas first, so nothing inside an area is painted over by it.

    The firmware fills areas in block order. Source order is arbitrary, which
    hid lakes, woods and pitches under the park around them. Sizes are those of
    the whole source component, before any block clips or splits it, so every
    piece keeps its place; equal sizes keep source order.

    Marinas and swimming areas describe how a water surface is used. They go
    right before the water they lie on, whatever their size, so the water stays
    visible and only their dry part shows. Nature reserves go before everything:
    they only show where nothing else is mapped.
    """
    sizes = [feat['geom'].area for feat in polygons]
    water = [
        index for index, feat in enumerate(polygons) if feat['type'] == WATER_AREA_TYPE
    ]
    tree = STRtree([polygons[index]['geom'] for index in water])

    def key(index):
        size = sizes[index]
        if polygons[index]['type'] in DESIGNATION_AREA_TYPES:
            return 0, -size, 0
        if polygons[index]['type'] not in WATER_USE_AREA_TYPES:
            return 1, -size, 1
        geom = polygons[index]['geom']
        covering = [
            sizes[water[found]]
            for found in tree.query(geom, predicate='intersects').tolist()
            if intersection(geom, polygons[water[found]]['geom']).area > 0
        ]
        return 1, -max([size, *covering]), 0

    return [polygons[index] for index in sorted(range(len(polygons)), key=key)]


def _linear_parts(value):
    """Return the line members of a line/block intersection, in GEOS order.

    A line that enters the block and also touches its boundary at an isolated
    point comes back as a GeometryCollection holding that point beside the
    line parts, and a line crossing a block corner within a nanometre comes
    back as that corner point alone. Points have no length to draw, so they
    are dropped; clip_lines counts the lines left with nothing to draw. Any
    other geometry type is unexpected and fails closed.
    """
    if type(value) == LineString:
        return [value]
    if type(value) in (Point, shapely.MultiPoint):
        return []
    assert type(value) in (MultiLineString, GeometryCollection), type(value)
    parts = []
    for child in value.geoms:
        parts.extend(_linear_parts(child))
    return parts


def _record_line_clip_without_length(diagnostics, result):
    """Count a line that passed the block test but left nothing to draw."""
    if diagnostics is None:
        return
    diagnostics["lineClipsWithoutLength"] = diagnostics.get("lineClipsWithoutLength", 0) + 1
    by_result = diagnostics.setdefault("lineClipsWithoutLengthByResult", {})
    code = "empty" if result.is_empty else result.geom_type
    by_result[code] = by_result.get(code, 0) + 1


def merge_geometry_diagnostics(target, source):
    """Add the counts of one diagnostics mapping into another.

    Sum counters and keep the first bounded set of invalid geometry samples.
    """
    for key, value in source.items():
        if key == "droppedGeometrySamples":
            samples = target.setdefault(key, [])
            samples.extend(value[:MAX_GEOMETRY_DROP_SAMPLES - len(samples)])
        elif isinstance(value, dict):
            merge_geometry_diagnostics(target.setdefault(key, {}), value)
        else:
            target[key] = target.get(key, 0) + value


def clip_lines( features, bbox: Polygon, label_diagnostics=None, geometry_diagnostics=None): #TODO remove feats that are fully contained, return remaining
    """ Clip lines to the box area. Each line can be splitted into one or several lines.
        Returns a list of LineStrings. A line that keeps no drawable part in
        the block (a corner contact point, or a line so short that GEOS
        reduces it to an empty line) is skipped and counted in
        geometry_diagnostics.
    """
    clipped = []
    for feat in features:
        line = feat['geom']
        # BlockFeatureIndex only omits features this test would skip; keep
        # every per-feature effect below it.
        assert type( line) == LineString, type(line)
        if not bbox.intersects( line) or bbox.touches( line): continue
        parts = intersection( line, bbox)
        line_parts = _linear_parts( parts)
        if not parts.is_valid: continue
        emitted = 0
        for p in line_parts:
            # An empty part (a line about one ULP long) has NaN bounds that
            # would abort the FMB writer.
            if p.is_valid and not p.is_empty:
                emitted += 1
                new_feat = dict( feat)
                new_feat['geom'] = p
                new_feat['bbox'] = p.bounds
                candidates = []
                for candidate in feat.get('label_candidates', []):
                    midpoint = Point(candidate['midpoint'])
                    if bbox.covers(midpoint) and p.distance(midpoint) <= 1.5:
                        candidates.append(candidate)
                new_feat['label_candidates'] = candidates
                if label_diagnostics is not None and new_feat.get('label_tags'):
                    label_diagnostics['namedRoadsClipped'] = \
                        label_diagnostics.get('namedRoadsClipped', 0) + 1
                    label_diagnostics['clippedCandidates'] = \
                        label_diagnostics.get('clippedCandidates', 0) + len(candidates)
                    dropped = len(feat.get('label_candidates', [])) - len(candidates)
                    label_diagnostics['candidatesRejectedByBlockOwnership'] = \
                        label_diagnostics.get('candidatesRejectedByBlockOwnership', 0) + max(0, dropped)
                clipped.append( new_feat)
        if not emitted:
            _record_line_clip_without_length( geometry_diagnostics, parts)
    return clipped

def _polygonal_parts(value):
    if isinstance(value, Polygon):
        return [] if value.is_empty else [value]
    if isinstance(value, (MultiPolygon, GeometryCollection)):
        parts = []
        for child in value.geoms:
            parts.extend(_polygonal_parts(child))
        return parts
    return []


def _snap_to_fmb_precision(polygon):
    """Return the valid polygonal area representable by FMB coordinates.

    Directly rounding each ring can collapse a narrow edge or make a hole
    touch its shell.  GEOS' valid-output precision model performs the same
    one-metre reduction while repairing those topology changes before the
    hole-free decomposition is generated.
    """

    try:
        snapped = set_precision(
            polygon,
            grid_size=_FMB_COORDINATE_GRID_SIZE,
            mode="valid_output",
        )
    except (GEOSException, ValueError) as exc:
        raise GenericGeometryError(
            "generic polygon could not be reduced to FMB coordinate precision"
        ) from exc

    parts = [
        _canonicalize_shapely_polygon(part)
        for part in _polygonal_parts(snapped)
        if not part.is_empty and part.area > 0
    ]
    parts.sort(key=_polygon_sort_key)
    return parts


def _hole_links(polygon, rings):
    """Pick the vertex pairs that tie every ring of a polygon together.

    Returns ``{(ring, vertex): [(ring, vertex), ...]}`` for a spanning tree of
    the rings. Links are the shortest Delaunay edges, and only leave the
    polygon if no inner edge reaches a ring.
    """
    owners = {}
    parents = list(range(len(rings)))
    links = {}

    def root(ring):
        while parents[ring] != ring:
            parents[ring] = parents[parents[ring]]
            ring = parents[ring]
        return ring

    def link(first, second):
        first_root, second_root = root(first[0]), root(second[0])
        if first_root == second_root:
            return
        parents[second_root] = first_root
        links.setdefault(first, []).append(second)
        links.setdefault(second, []).append(first)

    for ring, points in enumerate(rings):
        for vertex, point in enumerate(points):
            # Rings may touch in a vertex: joined without any bridge.
            link(owners.setdefault(point, (ring, vertex)), (ring, vertex))

    edges = shapely.get_parts(
        shapely.delaunay_triangles(shapely.MultiPoint(sorted(owners)), only_edges=True)
    )
    ends = [
        tuple(sorted(tuple(point) for point in edge))
        for edge in shapely.get_coordinates(edges).reshape(-1, 2, 2).tolist()
    ]
    between = [
        index for index, (first, second) in enumerate(ends)
        if owners[first][0] != owners[second][0]
    ]
    shapely.prepare(polygon)
    inside = shapely.covers(polygon, edges[between])
    for _, _, first, second in sorted(
        (not covered, math.dist(*ends[index]), *ends[index])
        for index, covered in zip(between, inside.tolist())
    ):
        link(owners[first], owners[second])
    if len({root(ring) for ring in range(len(rings))}) != 1:
        raise GenericGeometryError("generic polygon holes could not be joined")
    return links


def _join_holes(polygon):
    """Return the polygon as one ring, with zero-width bridges to its holes.

    FMB areas have a single ring, which the firmware fills by the even-odd
    rule. A bridge is walked once in each direction, so it cancels out and the
    holes stay open. The area stays one record: the reader can judge its size
    and draw it as a whole, which it cannot do for a lake cut into triangles.
    """
    polygon = shapely.geometry.polygon.orient(polygon)
    if not polygon.interiors:
        return polygon
    rings = [
        [tuple(point) for point in ring.coords[:-1]]
        for ring in (polygon.exterior, *polygon.interiors)
    ]
    links = _hole_links(polygon, rings)

    walk = [rings[0][0]]
    joined = {0}
    # Each entry is a ring being walked: [ring, first vertex, steps, links left].
    stack = [[0, 0, 0, list(links.get((0, 0), ()))]]
    while stack:
        entry = stack[-1]
        ring, first, steps, pending = entry
        points = rings[ring]
        if pending:
            other_ring, other_vertex = pending.pop()
            if other_ring not in joined:
                joined.add(other_ring)
                walk.append(rings[other_ring][other_vertex])
                stack.append([
                    other_ring, other_vertex, 0,
                    list(links.get((other_ring, other_vertex), ())),
                ])
            continue
        steps += 1
        vertex = (first + steps) % len(points)
        walk.append(points[vertex])
        if steps < len(points):
            entry[2:] = [steps, list(links.get((ring, vertex), ()))]
            continue
        stack.pop()
        if stack:
            ring, first, steps, _ = stack[-1]
            walk.append(rings[ring][(first + steps) % len(rings[ring])])

    walk = [
        point for index, point in enumerate(walk)
        if index == 0 or point != walk[index - 1]
    ]
    _validate_joined_ring(polygon, walk)
    return Polygon(walk)


def _validate_joined_ring(polygon, walk):
    """Prove that an even-odd fill of ``walk`` covers exactly ``polygon``.

    Edges walked an even number of times cancel. What is left must be the
    polygon's own boundary, edge for edge.
    """
    def edges(points):
        return [
            (min(pair), max(pair)) for pair in zip(points, points[1:])
        ]

    odd = set()
    for edge in edges(walk):
        odd ^= {edge}
    boundary = set()
    for ring in (polygon.exterior, *polygon.interiors):
        boundary ^= set(edges([tuple(point) for point in ring.coords]))
    if walk[0] != walk[-1] or odd != boundary:
        raise GenericGeometryError("joining generic polygon holes changed its area")


def _area_point_count(polygon):
    return shapely.get_num_coordinates(polygon) + 2 * len(polygon.interiors)


def _bounded_area_parts(polygon):
    """Halve an area until each part fits the reader's per-area workspace."""
    min_x, min_y, max_x, max_y = polygon.bounds
    width, height = max_x - min_x, max_y - min_y
    if _area_point_count(polygon) <= MAX_AREA_POINTS or max(width, height) < 2:
        return [polygon]
    if width >= height:
        middle = math.floor(min_x + width / 2)
        halves = (geometry.box(min_x, min_y, middle, max_y),
                  geometry.box(middle, min_y, max_x, max_y))
    else:
        middle = math.floor(min_y + height / 2)
        halves = (geometry.box(min_x, min_y, max_x, middle),
                  geometry.box(min_x, middle, max_x, max_y))
    return [
        bounded
        for half in halves
        for part in _polygonal_parts(intersection(polygon, half))
        for snapped in _snap_to_fmb_precision(part)
        for bounded in _bounded_area_parts(snapped)
    ]


def _clipped_polygon_parts(feat, bbox):
    polygon = feat['geom']
    if not isinstance(polygon, Polygon):
        raise GenericGeometryError("generic polygon feature is not a Polygon")
    # BlockFeatureIndex only omits features this test would skip.
    if not bbox.intersects(polygon) or bbox.touches(polygon):
        return
    parts = intersection(polygon, bbox)
    if not parts.is_valid:
        raise GenericGeometryError("clipping produced invalid generic geometry")
    canonical_parts = [
        _canonicalize_shapely_polygon(part) for part in _polygonal_parts(parts)
    ]
    for part in sorted(canonical_parts, key=_polygon_sort_key):
        for snapped in _snap_to_fmb_precision(part):
            yield from _bounded_area_parts(snapped)


def _source_geometry_key(feat):
    return feat.get('_source_geometry_key', str(feat.get('id', '')))


def _record_polygon_drop(diagnostics, feat, min_x, min_y, exc):
    reason = (
        str(exc)[:160] if isinstance(exc, GenericGeometryError)
        else "GEOS operation failed while clipping generic polygon"
    )
    _record_geometry_drop(
        diagnostics,
        "invalid_block_polygon",
        sample={
            "blockOrigin": [int(min_x), int(min_y)],
            "component": int(feat.get('_source_geometry_component', 0)),
            "reason": reason,
            "sourceGeometryKey": str(_source_geometry_key(feat))[:80],
        },
    )


def clip_polygons(
    features,
    bbox: Polygon,
    *,
    max_pieces_per_source=MAX_GENERIC_POLYGON_PIECES_PER_SOURCE,
    max_pieces_per_block=MAX_GENERIC_POLYGON_PIECES_PER_BLOCK,
    geometry_diagnostics=None,
):
    """Return each polygon clipped to the block, one ring per part, in drawing order."""
    clipped = []
    source_piece_counts = {}
    min_x, min_y = bbox.bounds[:2]
    for feat in features:
        source_key = _source_geometry_key(feat)
        source_count = source_piece_counts.get(source_key, 0)
        feature_clipped = []
        try:
            for part in _clipped_polygon_parts(feat, bbox):
                if source_count >= max_pieces_per_source:
                    raise GenericGeometryLimitError(
                        "generic polygon clipping exceeded its piece budget"
                    )
                if len(clipped) + len(feature_clipped) >= max_pieces_per_block:
                    raise _PolygonBlockLimitError(
                        "generic polygon clipping exceeded its piece budget"
                    )
                source_count += 1
                new_feat = dict(feat)
                new_feat['geom'] = _join_holes(part)
                new_feat['bbox'] = part.bounds
                feature_clipped.append(new_feat)
        except GenericGeometryLimitError:
            # Preserve the limits for direct callers. Tile generation can
            # recover from an aggregate overflow using its final slot budget.
            raise
        except (GenericGeometryError, GEOSException) as exc:
            # Generic OSM polygons are decorative map context. One malformed
            # source component must not make an otherwise valid regional map
            # unavailable. Keep the drop atomic so a failed component is
            # never partially encoded, and retain bounded source/block detail
            # for later diagnosis.
            _record_polygon_drop(geometry_diagnostics, feat, min_x, min_y, exc)
            continue

        source_piece_counts[source_key] = source_count
        clipped.extend(feature_clipped)
    return clipped


def _polygon_priority(feature_type, area, index):
    # Retain land use, parks and water before small building footprints.
    return feature_type.startswith("building."), -area, index


def _clip_overfull_polygon_block(features, bbox, budget, max_pieces_per_source, diagnostics):
    # Rank the original OSM components by clipped area without storing their
    # clipped parts. Only contenders for the remaining firmware slots are clipped.
    candidates = []
    min_x, min_y = bbox.bounds[:2]
    for index, feat in enumerate(features):
        try:
            area = math.fsum(part.area for part in _clipped_polygon_parts(feat, bbox))
        except (GenericGeometryError, GEOSException) as exc:
            _record_polygon_drop(diagnostics, feat, min_x, min_y, exc)
            continue
        if area > 0:
            candidates.append(_polygon_priority(feat['type'], area, index))

    kept = {}
    source_piece_counts = {}
    remaining = budget
    for _, _, index in sorted(candidates):
        if remaining == 0:
            break
        feat = features[index]
        source = _source_geometry_key(feat)
        source_count = source_piece_counts.get(source, 0)
        try:
            pieces = clip_polygons(
                [feat], bbox,
                max_pieces_per_source=max_pieces_per_source - source_count,
                max_pieces_per_block=remaining,
                geometry_diagnostics=diagnostics,
            )
        except _PolygonBlockLimitError:
            # Stop as soon as this component cannot fit the remaining slots.
            continue
        if pieces:
            source_piece_counts[source] = source_count + len(pieces)
            kept[index] = pieces
            remaining -= len(pieces)

    # Priority is for admission only. Preserve the original rendering order.
    selected = [piece for index in sorted(kept) for piece in kept[index]]
    return selected, len(candidates) - len(kept)


def clip_polygons_to_tile_budget(
    features: list[dict], bbox, line_count, feature_limit, *, geometry_diagnostics=None,
    max_pieces_per_source=MAX_GENERIC_POLYGON_PIECES_PER_SOURCE,
    max_pieces_per_block=MAX_GENERIC_POLYGON_PIECES_PER_BLOCK,
):
    """Reserve slots for every line before selecting whole polygon components."""
    polygon_budget = _available_polygon_slots(line_count, feature_limit)
    # Keep the ordinary path and its output order. Discard its partial
    # diagnostics if the aggregate guard requires a second pass.
    block_diagnostics = {} if geometry_diagnostics is not None else None
    try:
        polygons = clip_polygons(
            features, bbox, max_pieces_per_source=max_pieces_per_source,
            max_pieces_per_block=max_pieces_per_block,
            geometry_diagnostics=block_diagnostics,
        )
    except _PolygonBlockLimitError:
        overfull = True
    else:
        overfull = False
        if geometry_diagnostics is not None:
            merge_geometry_diagnostics(geometry_diagnostics, block_diagnostics)
        selected = fit_polygons_to_feature_budget(polygons, line_count, feature_limit)
        omitted_pieces = len(polygons) - len(selected)
        omitted_components = 0

    if overfull:
        selected, omitted_components = _clip_overfull_polygon_block(
            features, bbox, min(polygon_budget, max_pieces_per_block),
            max_pieces_per_source, geometry_diagnostics,
        )
        omitted_pieces = 0

    if geometry_diagnostics is not None and (overfull or omitted_pieces):
        budget = geometry_diagnostics.setdefault(
            "tileFeatureBudget", {"affectedTiles": 0, "omittedPolygons": 0, "samples": []},
        )
        budget["affectedTiles"] += 1
        budget["omittedPolygons"] += omitted_pieces
        sample = {
            "blockOrigin": [int(value) for value in bbox.bounds[:2]],
            "lines": line_count,
            "polygonsWritten": len(selected),
        }
        if overfull:
            budget["overfullTiles"] = budget.get("overfullTiles", 0) + 1
            budget["omittedComponents"] = budget.get("omittedComponents", 0) + omitted_components
            sample["omittedComponents"] = omitted_components
        else:
            sample["polygonsBefore"] = len(polygons)
        if len(budget["samples"]) < MAX_GEOMETRY_DROP_SAMPLES:
            budget["samples"].append(sample)
    return selected


def _available_polygon_slots(line_count, feature_limit):
    polygon_budget = feature_limit - line_count
    if polygon_budget < 0:
        raise GenericGeometryLimitError(
            f"tile has {line_count} lines, exceeding its {feature_limit}-feature limit"
        )
    return polygon_budget


def fit_polygons_to_feature_budget(polygons, line_count, feature_limit):
    """Keep every line and reduce polygon detail only on overfull tiles."""
    polygon_budget = _available_polygon_slots(line_count, feature_limit)
    if len(polygons) <= polygon_budget:
        return polygons

    # Clipping can split one polygon into multiple hole-free pieces. Keep or
    # omit the whole component so a retained area does not develop gaps.
    groups = {}
    for index, polygon in enumerate(polygons):
        source = polygon.get("_source_geometry_key")
        key = (
            (source, polygon.get("_source_geometry_component"))
            if source is not None else (None, index)
        )
        groups.setdefault(key, []).append(index)

    def priority(indices):
        feature_type = polygons[indices[0]]["type"]
        area = math.fsum(polygons[index]["geom"].area for index in indices)
        return _polygon_priority(feature_type, area, indices[0])

    retained = set()
    for indices in sorted(groups.values(), key=priority):
        if len(indices) <= polygon_budget:
            retained.update(indices)
            polygon_budget -= len(indices)
    return [polygon for index, polygon in enumerate(polygons) if index in retained]


class BlockFeatureIndex:
    """Offer each block clip only the features that can affect it, in order.

    clip_lines() and clip_polygons() skip a feature whose geometry does not
    intersect the block before it adds a part, spends a piece budget or
    records a diagnostic, and GEOS rejects disjoint envelopes before any
    other work. An STRtree envelope query therefore returns a superset of the
    features a full scan keeps. Sorting the hits back into list order keeps
    piece budgets, label counters and output bytes identical to scanning
    every feature. Geometries the clip functions reject by type, and empty or
    non-finite ones, are offered to every block so the legacy assertion and
    per-block drop diagnostics stay unchanged.
    """

    def __init__(self, features, accepts):
        self.features = features
        accepted = [
            position
            for position, feature in enumerate(features)
            if accepts(feature['geom'])
        ]
        geometries = np.empty(len(accepted), dtype=object)
        geometries[:] = [features[position]['geom'] for position in accepted]
        finite = np.isfinite(shapely.bounds(geometries)).all(axis=1)
        self._indexed = np.asarray(accepted, dtype=np.intp)[finite]
        self._always = np.setdiff1d(
            np.arange(len(features), dtype=np.intp),
            self._indexed,
            assume_unique=True,
        )
        self._tree = shapely.STRtree(geometries[finite]) if finite.any() else None

    @classmethod
    def for_lines(cls, features):
        # clip_lines() asserts this exact type for every feature it visits.
        return cls(features, lambda geom: type(geom) == LineString)

    @classmethod
    def for_polygons(cls, features):
        # clip_polygons() records anything else as a dropped component.
        return cls(features, lambda geom: isinstance(geom, Polygon))

    def candidates(self, block: Polygon):
        positions = self._always
        if self._tree is not None:
            positions = np.union1d(
                self._indexed[self._tree.query(block)], positions
            )
        return [self.features[position] for position in positions.tolist()]


def color_to_24bits( color565):
    """ Convert color codification. 
        Some displays use RGB565 schema: 5 bits, 6 bits, 5 bits.
    """
    color565 = int( color565, 16) # convert from hex string
    r = (color565 >> 8) & 0xF8
    r |= (r >> 5)
    g = (color565 >> 3) & 0xFC
    g |= (g >> 6)
    b = (color565 << 3) & 0xF8
    b |= (b >> 5)
    return (b << 16) | (g << 8) | r  # for some reason it expects the channels in reverse order (bgr)


def draw_feature(image, draw: ImageDraw, feat, min_x, min_y, image_size):
    image_width, image_height = image_size
    coords = feat['geom'].exterior.coords if type( feat['geom']) == Polygon else feat['geom'].coords
    points = [ (( x-min_x), image_height-(y-min_y) ) for x,y in coords]
    color = color_to_24bits( feat['color'])    
    if feat['geom_type'] == 'polygon':
        left = max(0, math.floor(min(point[0] for point in points)) - 1)
        top = max(0, math.floor(min(point[1] for point in points)) - 1)
        right = min(image_width, math.ceil(max(point[0] for point in points)) + 2)
        bottom = min(image_height, math.ceil(max(point[1] for point in points)) + 2)
        if right <= left or bottom <= top:
            return
        mask = Image.new("L", (right - left, bottom - top), color=0)
        mask_draw = ImageDraw.Draw(mask)

        def local_points(ring):
            return [
                (x - min_x - left, image_height - (y - min_y) - top)
                for x, y in ring.coords
            ]

        mask_draw.polygon(local_points(feat['geom'].exterior), fill=255)
        for interior in feat['geom'].interiors:
            mask_draw.polygon(local_points(interior), fill=0)
        image.paste(color, (left, top, right, bottom), mask)
    else:
        width = max( round( feat['width']), 1) if feat['width'] else 1
        draw.line( points, fill = color, width = width)


def render_map(
    features,
    file_name,
    min_x,
    min_y,
    image_size=(IMG_WIDTH, IMG_HEIGHT),
):
    """Export an image of the features
    """
    image = Image.new("RGB", image_size, color=BACKGROUND_COLOR)
    draw = ImageDraw.Draw(image)
    for feat in features:
        draw_feature(
            image,
            draw,
            feat,
            min_x=min_x,
            min_y=min_y,
            image_size=image_size,
        )
    image.save( file_name)
