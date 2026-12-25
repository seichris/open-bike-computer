"""What may still be drawn of a building relation the source holds only in part.

Public extracts contain relations whose member was deleted or never exported.
GDAL ignores such a multipolygon completely and one of them must not stop a
whole region, but nothing may be guessed either. Only the lost member's role
decides:

- a lost hole of a multipolygon leaves an outline that is still exact, so the
  area is drawn without that hole;
- a lost piece of the outline leaves a shape nobody can know, so that relation
  is left out. Its remaining ways keep whatever their own tags say;
- any other lost member (a part, an entrance, a label) is simply absent.

This applies only to members proven to be missing from the source itself. A
member the source contains but our own scan, clip or conversion lost is an
error, and the callers fail on it.
"""

from __future__ import annotations

from collections import Counter
from collections.abc import Collection, Mapping, Sequence

# Relation types GDAL assembles into the multipolygons layer.
AREA_RELATION_TYPES = frozenset({"multipolygon", "boundary"})
# GDAL does not need these ways to assemble an area.
_NOT_AN_OUTLINE_ROLES = frozenset({"inner", "subarea"})
_BUILDING_OUTLINE_ROLES = frozenset({"outline", "outer"})

Member = Mapping[str, str]


def drawable_members(
    tags: Mapping[str, str],
    members: Sequence[Member],
    missing: Collection[str],
    way_ends: Mapping[str, tuple[str, str]],
) -> list[Member] | None:
    """The members to keep, or ``None`` when the relation must be left out.

    ``missing`` holds the keys that are not in the source, or that belong to a
    relation which is itself left out. ``way_ends`` maps every present member
    way to its first and last node.
    """

    lost = [member for member in members if member["key"] in missing]
    kept = [member for member in members if member["key"] not in missing]
    kind = tags.get("type")
    if kind in AREA_RELATION_TYPES:
        if any(_is_outline_way(member) for member in lost):
            return None
        if any(member["type"] == "w" and member["role"] == "inner" for member in lost):
            kept = _without_open_holes(kept, way_ends)
            # Holes alone would come out as solid areas.
            if not any(_is_outline_way(member) for member in kept):
                return None
    elif kind == "building" and any(
        member["type"] in {"w", "r"} and member["role"] in _BUILDING_OUTLINE_ROLES
        for member in lost
    ):
        return None
    return kept or None


def _is_outline_way(member: Member) -> bool:
    return member["type"] == "w" and member["role"] not in _NOT_AN_OUTLINE_ROLES


def _without_open_holes(
    members: Sequence[Member], way_ends: Mapping[str, tuple[str, str]]
) -> list[Member]:
    """Drop the pieces of a hole whose other pieces are missing.

    An unclosed inner line could make GDAL assemble a wrong shape. A piece is
    dangling while one of its ends touches no other piece.
    """

    open_holes = {
        member["key"]: way_ends[member["key"]]
        for member in members
        if member["type"] == "w"
        and member["role"] == "inner"
        and way_ends[member["key"]][0] != way_ends[member["key"]][1]
    }
    dropped: set[str] = set()
    while True:
        uses = Counter(
            node
            for key, ends in open_holes.items()
            if key not in dropped
            for node in ends
        )
        dangling = {
            key
            for key, ends in open_holes.items()
            if key not in dropped and any(uses[node] < 2 for node in ends)
        }
        if not dangling:
            break
        dropped |= dangling
    return [member for member in members if member["key"] not in dropped]
