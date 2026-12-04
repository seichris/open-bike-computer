"""Generate a bounded render-only side table for the signed Orchard demo pack."""
from collections import Counter
from hashlib import sha256
import json
import math
from pathlib import Path
import re
import struct
import sys
import zlib

from PIL import ImageColor
from shapely import make_valid
from shapely.geometry import Polygon, box
from shapely.ops import transform
from shapely.strtree import STRtree
from shapely.wkb import loads


PACK_ID = "malaysia-singapore-and-brunei-aa84750713"
PACK_RECEIPT = "805bf4b40698c9ecaa7c8cc2586b84de2d110da7dcde3d9f2bc611e06852c0e3"
PACK_HASH = "2771ff60d5d94ee7f1b4b85d0f1495b5a3c5790d3febfd15ad756cde420d6539"
RADIUS = 6378137
SCOPE = (103.815, 1.2948, 103.852, 1.3138)
ROOF_MATERIAL = {"roof_tiles": "ad8d78", "tiles": "ad8d78", "clay": "af8f7d", "slate": "8e929c",
                 "metal": "9fa8af", "concrete": "b9b7af", "asphalt": "95959a",
                 "grass": "93a08b", "glass": "a3afb7"}
WALL_MATERIAL = {"brick": "ac8c83", "stone": "aaa096", "concrete": "b4b5ad",
                 "glass": "94aab5", "steel": "a5aab1", "wood": "aa9b85",
                 "plaster": "beb4a3", "sandstone": "b7a78f"}
WALL_TYPE = {"retail": "b5a99b", "commercial": "a1aab0", "office": "a2adb4",
             "hotel": "bbb2a3", "apartments": "b2aba0", "residential": "b5ac9e",
             "house": "b7ac9a", "terrace": "b4a695", "church": "b4a893",
             "school": "b6ad9f", "hospital": "b9b8af"}

def x(lon):
    return RADIUS * math.radians(lon)

def y(lat):
    return RADIUS * math.asinh(math.tan(math.radians(lat)))

def lng(world):
    return math.degrees(world / RADIUS)

def lat(world):
    return math.degrees(math.atan(math.sinh(world / RADIUS)))

def color(value):
    name = (value or "").strip().lower()
    if not re.fullmatch(r"#[0-9a-f]{3}(?:[0-9a-f]{3})?|[a-z]+", name):
        return None
    try:
        return int(bytes(ImageColor.getrgb(name)).hex(), 16)
    except ValueError:
        return None

def fallback(table, key):
    value = table.get(key)
    return int(value, 16) if value else None

def tinted(base, tag):
    if tag is None:
        return base
    return sum(((((base >> shift) & 255) * 4 + ((tag >> shift) & 255) + 2) // 5) << shift
               for shift in (0, 8, 16))


def architectural_colors(feature):
    material = (feature["tags"].get("roof:material") or "").strip().lower()
    roof_material = {
        "concrete": 0x505858,
        "roof_tiles": 0x665047, "tiles": 0x665047, "clay": 0x665047,
        "slate": 0x484C52,
        "metal": 0x566064, "zinc": 0x566064, "steel": 0x566064,
    }.get(material, 0x505858)
    roof_tag = feature["roof"] if feature["roof_source"] == "tag" else None
    wall_tag = feature["wall"] if feature["wall_source"] == "tag" else None
    return (tinted(0x50514B, roof_tag), tinted(0x343A3D, wall_tag),
            tinted(roof_material, roof_tag))


def features(index):
    atlas = []
    extent = box(x(SCOPE[0]), y(SCOPE[1]), x(SCOPE[2]), y(SCOPE[3]))
    for line in index.open():
        feature = json.loads(line)
        tags = feature["tags"]
        roof, wall = color(tags.get("roof:colour")), color(tags.get("building:colour"))
        roof_source = "tag" if roof is not None else "material"
        wall_source = "tag" if wall is not None else "material"
        if roof is None:
            roof = fallback(ROOF_MATERIAL, tags.get("roof:material"))
        if wall is None:
            wall = fallback(WALL_MATERIAL, tags.get("building:material"))
        if wall is None and not feature["part"]:
            wall = fallback(WALL_TYPE, tags.get("building"))
            wall_source = "type"
        feature.update(roof=roof, wall=wall, roof_source=roof_source, wall_source=wall_source)
        geometry = loads(feature["wkb"], hex=True)
        g = make_valid(transform(lambda lon, lat: (x(lon), y(lat)), geometry))
        if g.area > 4 and extent.intersects(g):
            atlas.append((g, feature))
    return atlas

def sections(path):
    data = path.read_bytes()
    assert sha256(data).hexdigest() == PACK_HASH, "different pack"
    magic, _, _, manifest_size, signature_size, _, files, _ = struct.unpack_from("<8sHHIHHIQ", data)
    assert magic == b"BIKEMAP1"
    manifest = json.loads(data[32:32 + manifest_size])
    assert manifest["mapId"] == PACK_ID and len(manifest["files"]) == files
    offset = 32 + manifest_size + signature_size
    for item in manifest["files"]:
        content = data[offset:offset + item["bytes"]]
        offset += len(content)
        assert sha256(content).hexdigest() == item["sha256"]
        path = Path(item["path"])
        if path.suffix != ".fmb":
            continue
        tile_x, tile_y = map(int, path.stem.split("_"))
        big_x, big_y = int(path.parent.name[:4]), int(path.parent.name[4:])
        position = (big_x * 16 + tile_x, big_y * 16 + tile_y)
        directory = content.rindex(b"EXT4")
        n, = struct.unpack_from("<B", content, directory + 4)
        assert n == 4
        kind, _, _, start, length, checksum = struct.unpack_from("<BBHIII", content, directory + 8 + 16*3)
        payload = content[start:start+length]
        assert kind == 4 and (zlib.crc32(payload) & 0xffffffff) == checksum
        yield position, payload
    assert offset == len(data)

def records(payload):
    count, _, total_points = struct.unpack_from("<HHI", payload)
    offset = 8
    for index in range(count):
        _, flags, _, _, height, base, _, _, _, _, ring_count = struct.unpack_from("<BBBBHHhhhhH", payload, offset)
        offset += 18
        rings = []
        for _ in range(ring_count):
            points, hole, _ = struct.unpack_from("<HBB", payload, offset)
            offset += 4
            coordinates = list(struct.iter_unpack("<hh", payload[offset:offset+points*4]))
            offset += points*4 + (points+7)//8
            rings.append((hole, coordinates))
        yield index, flags, height, base, rings
    assert offset == len(payload)

def roof_mesh(poly, ring, feature, building_height, base):
    tags = feature["tags"]
    kind = tags.get("roof:shape")
    if kind not in {"gabled", "hipped"} or len(ring) != 4 or not poly.is_valid:
        return None
    if abs(poly.minimum_rotated_rectangle.area / poly.area - 1) > 0.09:
        return None
    lengths=[math.dist(ring[i], ring[(i+1)%4]) for i in range(4)]
    if min(lengths)<3:
        return None
    long_index=0 if lengths[0]+lengths[2]>=lengths[1]+lengths[3] else 1
    orientation=tags.get("roof:orientation", "along")
    if orientation not in ("along","across"):
        return None
    if orientation=="across":
        long_index=1-long_index
    corners=ring[long_index:]+ring[:long_index]
    left=tuple((a+b)/2 for a,b in zip(corners[0],corners[3]))
    right=tuple((a+b)/2 for a,b in zip(corners[1],corners[2]))
    if kind=="hipped":
        inset=min(0.45,(lengths[(long_index+1)%4]/2)/math.dist(left,right))
        left,right=(tuple(round(a+(b-a)*inset) for a,b in zip(left,right)),
                    tuple(round(b+(a-b)*inset) for a,b in zip(left,right)))
    rise=tags.get("roof:height","").strip()
    measured = bool(re.fullmatch(r"\d+(?:\.\d+)?(?: ?m)?", rise))
    if measured:
        rise_dm=round(10*float(rise.removesuffix("m").strip()))
    else:
        levels=tags.get("roof:levels","")
        rise_dm=round(24*float(levels)) if re.fullmatch(r"\d+(?:\.\d+)?", levels) else 22
    if not 5<=rise_dm<=55 or rise_dm>=building_height-base-12:
        return None
    return {"rise":rise_dm,"orientation":long_index,"kind":kind,
            "ridge":[tuple(round(v) for v in left),tuple(round(v) for v in right)],
            "heightSource":"tag" if measured else "estimated"}

def best_match(shapes, tree, polygon, flags):
    found=[]
    for candidate in tree.query(polygon, predicate="intersects"):
        g,f=shapes[int(candidate)]
        if bool(flags & 1) != f["part"]:
            continue
        intersection=g.intersection(polygon).area
        overlap=intersection/polygon.area
        iou=intersection/(polygon.area+g.area-intersection)
        if overlap>=0.66 and iou>=0.56:
            found.append((iou,overlap,f))
    if not found:
        return None
    found.sort(key=lambda row: (row[0],row[1]),reverse=True)
    if len(found)>1 and found[0][0]-found[1][0]<0.04:
        return None
    return found[0][2]

def generate(pack, osm, header, report):
    shapes=features(osm)
    tree=STRtree([g for g,_ in shapes])
    table=[]
    stats=Counter()
    spots=Counter()
    for (tile_x,tile_y),section in sections(pack):
        for index,flags,height,base,rings in records(section):
            if not rings or flags & 2 or rings[0][0]:
                continue
            shell=[(tile_x*4096+a,tile_y*4096+b) for a,b in rings[0][1]]
            poly=Polygon(shell)
            if not poly.is_valid or poly.area<5:
                continue
            feature=best_match(shapes,tree,poly,flags)
            if feature is None:
                continue
            stats["matched"]+=1
            roof,wall=feature["roof"],feature["wall"]
            mesh=None
            if len(rings)==1:
                mesh=roof_mesh(poly,rings[0][1],feature,height,base)
            muted_roof, muted_wall, material_roof = architectural_colors(feature)
            if (roof is None and wall is None and mesh is None
                    and material_roof == 0x505858):
                continue
            entry=dict(tile=[tile_x,tile_y], index=index, roof=roof, wall=wall, mesh=mesh,
                       mutedRoof=muted_roof, mutedWall=muted_wall, materialRoof=material_roof,
                       coordinates=[round(lng(poly.centroid.x),7),round(lat(poly.centroid.y),7)],
                       source=[feature["type"],feature["id"]])
            table.append(entry)
            for field in ("roof","wall"):
                if feature[field] is not None:
                    stats[field+"_"+feature[field+"_source"]]+=1
            if mesh:
                stats[mesh["kind"]]+=1
                stats["rise_"+mesh["heightSource"]]+=1
                longi,lati=entry["coordinates"]
                spots[math.floor(longi*1000)/1000,math.floor(lati*1000)/1000]+=1
    table.sort(key=lambda e: (*e["tile"], e["index"]))
    report.write_text(json.dumps({"source":str(osm),"counts":dict(stats),"clusters":[[list(key),val] for key,val in spots.most_common()], "entries":table},indent=2))
    with header.open("w") as output:
        print("// Generated by tools/OSM_Extract/scripts/singapore_demo_styles.py.",file=output)
        print("#pragma once\n#include <cstdint>\nnamespace singapore_demo {",file=output)
        print(f'inline constexpr char kMapRootSuffix[] = "/.maps/{PACK_RECEIPT}/";',file=output)
        print("struct Roof { uint8_t kind, orientation, riseDm; int16_t x0,y0,x1,y1; };",file=output)
        print("struct Style { uint16_t tileX,tileY,index; uint32_t roof,wall,mutedRoof,mutedWall,materialRoof; Roof mesh; };",file=output)
        print("inline constexpr uint32_t kNeutral = 0x1000000;",file=output)
        print("inline constexpr Style kStyles[] = {",file=output)
        for entry in table:
            mesh=entry["mesh"]
            shape=[0]*7
            if mesh:
                shape=[1 if mesh["kind"]=="gabled" else 2,mesh["orientation"],mesh["rise"],*mesh["ridge"][0],*mesh["ridge"][1]]
            roof=entry["roof"] if entry["roof"] is not None else 0x1000000
            wall=entry["wall"] if entry["wall"] is not None else 0x1000000
            prefix=",".join(map(str,[*entry["tile"],entry["index"]]))
            colors = ",".join(f"0x{entry[field]:06x}"
                              for field in ("mutedRoof", "mutedWall", "materialRoof"))
            print(f"  {{{prefix},0x{roof:06x},0x{wall:06x},{colors},{{"
                  + ",".join(map(str,shape)) + "}},", file=output)
        print("};\n} // namespace singapore_demo",file=output)
    print(dict(stats))
    print("Roof clusters:",spots.most_common(12))

if __name__=="__main__":
    generate(*map(Path,sys.argv[1:]))
