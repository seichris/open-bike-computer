"""Closed areas GDAL hides behind multipolygon and boundary relations.

GDAL's OSM driver never reports a closed area way on its own while it is an
``outer`` member of an assembled multipolygon or boundary relation; only the
relation geometry is emitted, with the relation's tags. Whatever the way itself
is (a building on a campus, a park in a borough, a wood on an island) is lost
unless the relation says the same thing.

The relation index lists every closed area way in that position. The ways are
converted on their own from a relation-free PBF, and this module compares them
with GDAL's real output to restore exactly what was lost.
"""

from __future__ import annotations

from collections.abc import Iterable, Mapping
from typing import Any, NamedTuple

from funcs import parse_tags

RELATION_OUTER_WAYS_KEY = "relationOuterWays"
# Relation types GDAL assembles into the multipolygons layer.
AREA_RELATION_TYPES = frozenset({"multipolygon", "boundary"})
BUILDING_KEYS = frozenset({"building", "building:part"})
# Tags that say what an area is: GDAL's closed_ways_are_polygons keys, building
# parts, and every key the map or POI configuration selects areas by. A test
# keeps this in step with those configurations.
AREA_KEYS = BUILDING_KEYS | {
    "aeroway", "amenity", "boundary", "craft", "geological", "healthcare",
    "highway", "historic", "landuse", "leisure", "military", "natural",
    "office", "place", "public_transport", "shop", "sport", "tourism",
}


def _is_set(value: Any) -> bool:
    return value not in (None, "", "no")


def feature_key(properties: Mapping[str, Any]) -> str:
    if properties.get("osm_way_id") not in (None, ""):
        return f"w{properties['osm_way_id']}"
    if properties.get("osm_id") not in (None, ""):
        return f"r{properties['osm_id']}"
    return ""


def is_closed_area_way(way: Any) -> bool:
    """Whether an osmium way is a closed ring that says what area it is."""

    nodes = way.nodes
    return (
        len(nodes) >= 4
        and nodes[0].ref == nodes[-1].ref
        and any(tag.k in AREA_KEYS and _is_set(tag.v) for tag in way.tags)
    )


def relation_outer_ways(value: Mapping[str, Any]) -> dict[str, list[str]]:
    """Validated ``relationOuterWays`` of a relation index document."""

    def valid_key(key: Any, kind: str) -> bool:
        return isinstance(key, str) and key[:1] == kind and key[1:].isdigit()

    ways = value.get(RELATION_OUTER_WAYS_KEY, {})
    if not isinstance(ways, dict) or any(
        not valid_key(key, "w")
        or not isinstance(relations, list)
        or not relations
        or any(not valid_key(relation, "r") for relation in relations)
        or relations != sorted(set(relations))
        for key, relations in ways.items()
    ):
        raise ValueError(f"{RELATION_OUTER_WAYS_KEY} is invalid")
    return ways


def _area_tags(properties: Mapping[str, Any]) -> dict[str, str]:
    tags = parse_tags(properties.get("other_tags"))
    tags.update(
        (key, str(properties[key]))
        for key in AREA_KEYS
        if properties.get(key) not in (None, "")
    )
    return {
        key: value for key, value in tags.items() if key in AREA_KEYS and _is_set(value)
    }


def _without_tags(properties: Mapping[str, Any], keys: set[str]) -> dict[str, Any]:
    kept = {key: value for key, value in properties.items() if key not in keys}
    other = kept.get("other_tags")
    if isinstance(other, str) and other:
        # GDAL writes other_tags as an hstore string: "key"=>"value","key"=>...
        pairs = [
            pair
            for pair in other.removeprefix('"').removesuffix('"').split('","')
            if pair.split('"=>"', 1)[0] not in keys
        ]
        if pairs:
            kept["other_tags"] = '"' + '","'.join(pairs) + '"'
        else:
            del kept["other_tags"]
    return kept


class RestoredOuters(NamedTuple):
    # Lost entirely: used like any other closed way, buildings included.
    areas: list[dict[str, Any]]
    # The relation supplies the building on this footprint, so the way must not
    # compete with it as a building source. What else it is still gets drawn.
    not_building: list[dict[str, Any]]
    # The way is that building too, and buildings are drawn as buildings only;
    # what else it says (a restaurant, a museum) matters to POIs alone.
    poi_only: list[dict[str, Any]]


def lost_relation_outers(
    polygon_features: Iterable[Mapping[str, Any]],
    candidate_features: Iterable[Mapping[str, Any]],
    outer_relations: Mapping[str, list[str]],
) -> RestoredOuters:
    """Return the candidate areas, or the parts of them, GDAL's output lost.

    A candidate is untouched by the loss when the way itself was emitted (a
    relation GDAL could not assemble, for example one cut by clipping, leaves
    its ways in place). Otherwise each tag that one of its emitted relations
    repeats is already on the map and is removed, so nothing is drawn or listed
    twice; that includes an old-style multipolygon, which GDAL tags from one of
    its outers. A candidate comes back only with what is left. Any building tag
    on the relation carries the footprint, whatever its value.
    """

    listed_relations = {
        relation for relations in outer_relations.values() for relation in relations
    }
    present = set()
    relation_tags: dict[str, dict[str, str]] = {}
    for feature in polygon_features:
        properties = feature.get("properties") or {}
        key = feature_key(properties)
        present.add(key)
        if key in listed_relations:
            relation_tags[key] = _area_tags(properties)

    restored = RestoredOuters([], [], [])
    for feature in candidate_features:
        properties = feature.get("properties") or {}
        key = feature_key(properties)
        if key not in outer_relations:
            raise ValueError("a restored area is not a listed relation outer way")
        if key in present:
            continue
        present.add(key)
        carriers = [
            relation_tags[relation]
            for relation in outer_relations[key]
            if relation in relation_tags
        ]
        tags = _area_tags(properties)
        carried = {
            name
            for name, value in tags.items()
            if any(carrier.get(name) == value for carrier in carriers)
        }
        target = restored.areas
        if any(BUILDING_KEYS & carrier.keys() for carrier in carriers):
            is_building = bool(BUILDING_KEYS & tags.keys())
            target = restored.poi_only if is_building else restored.not_building
            carried |= BUILDING_KEYS
        if tags.keys() - carried:
            target.append({**feature, "properties": _without_tags(properties, carried)})
    return restored
