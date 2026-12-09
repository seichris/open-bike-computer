#!/usr/bin/env python3
"""Valhalla's tagging rules, changed for a graph that only bicycles use.

The pinned image carries the rules, graph.lua, inside valhalla_build_tiles.
This writes them out with the changes below, and build_graph.py points
Valhalla at the result. The rules are checked against the SHA-256 of the
image they were read from, so another image stops the build until the
changes are reviewed for it.

    python3 graph_lua.py /usr/local/bin/valhalla_build_tiles /work/graph.lua [--all-bridges]

It runs inside the build container, with the image's own Python, and before
it writes the rules it puts the tag sets of `CASES` through them with the
image's own LuaJIT: a change that no longer answers as described below stops
the build. The SHA-256 says the image's rules are the ones the changes were
read against; the cases say the changed rules mean what this file says.

Private access, in every build. Valhalla marks a way destination-only when
`access`, `motor_vehicle`, `motorcar` or `vehicle` is `private`,
`destination`, `customers`, `delivery`, `permit` or `residents`, and a gate
or bollard private when `access` or `motor_vehicle` is. A second rule, no
through traffic, reads `access` alone for all of those values but `private`
and sets the same mark. The mark is one bit for every travel mode, and
bicycle costing charges 600 to enter such a way and 450 to pass such a
barrier. A street closed to private cars and open to bicycles, such as a bus
and taxi street or a limited-traffic zone, carries the mark too. On
2026-12-02 every mode went 574 m and 41 m of climb around Rua do Arsenal in
Lisbon (`motor_vehicle=private`, `psv=designated`): the 600 was as much as
some 700 m of that route cost. The changed rules read the tags that apply to
a bicycle, most specific first, the order Valhalla takes them in for bicycle
access itself: `bicycle` when the way or barrier has it, else `vehicle`,
else `access`. `motor_vehicle` and `motorcar` no longer count, and
`bicycle=yes` clears a way that `access` restricts. A driveway, a parking
aisle and a drive-through keep the mark: Valhalla sets it from the way's
use, not from these rules. The truck's mark (`private_hgv`) follows the
same line and changes with it; no truck is routed on this graph.

English street names, in every build. Valhalla keeps the names of a way that
are in a language of its country's list, and outside a few countries that
list holds the local language alone: `name:en` is read and dropped. A street
of Dubai, Athens or Seoul then has one name, in a script many riders cannot
read and the Bicino cannot draw. On 2026-12-09 that was 63 of 67 Dubai
instructions with a name outside Latin script. The changed rule reads `name`:
when it holds letters of another script and no Latin word, it adds the way's
`name:en` to it, or else its `int_name`, as a second value of the same tag,
which Valhalla keeps whatever the country. The added name must hold a Latin
word and no letter of another script. Valhalla then prints both names, as it
already does where English is on the list, and the route service keeps the
one the rider reads. A name that is in Latin script, or in two scripts
already, is not changed. Names of junctions and on signs are not touched.

Every bridge, with --all-bridges. Valhalla grades a bridge from the heights
at its two ends and every other edge from the terrain under it. Its rules
call a way a bridge only when `bridge` is `yes` or `1`. A bascule bridge
tagged `bridge=movable`, a `viaduct` or a `boardwalk` is then graded from
what lies below the deck. A surface model holds the deck, so that went
unnoticed. A terrain model such as USGS 3DEP holds the water or the ground
under it: on 2026-11-26 the Michigan Avenue bridge in Chicago read 12% down
and up. With the flag every `bridge` value but `no`, `false` and `0` is a
bridge.
"""

import argparse
import ctypes
import ctypes.util
import hashlib
from pathlib import Path

# graph.lua of ghcr.io/valhalla/valhalla-scripted@sha256:b523b803..., Valhalla 3.9.2.
GRAPH_LUA_SHA256 = "e594750d6dd407a55d627a5165da0901b7c1900411de96326bf2d4c1e7b2fe6e"
BRIDGE_RULE = b'  kv["bridge"] = bridge[kv["bridge"]] or "false"\n'
# The table still answers yes, 1 and no. Any other value that is present counts as a bridge, unless
# it says no in another way.
ALL_BRIDGES_RULE = (b'  kv["bridge"] = bridge[kv["bridge"]] or (kv["bridge"] and kv["bridge"] ~= "false"'
                    b' and kv["bridge"] ~= "0" and "true") or "false"\n')
PRIVATE_WAY_RULE = (b'  kv["private"] = any_in(private, kv["access"]) or\n'
                    b'                  any_in(private, kv["motor_vehicle"]) or\n'
                    b'                  any_in(private, kv["motorcar"]) or\n'
                    b'                  any_in(private, kv["vehicle"]) or\n'
                    b'                  "false"\n')
PRIVATE_NODE_RULE = (b'  kv["private"] = any_in(private, kv["access"]) or\n'
                     b'                  any_in(private, kv["motor_vehicle"]) or\n'
                     b'                  "false"\n')
# A way is destination-only when either mark is set, so both follow the same tags.
NO_THROUGH_RULE = b'  kv["no_thru_traffic"] = any_in(no_thru_traffic, kv["access"]) or "false"\n'
# The first of the three tags that is present decides alone: bicycle=yes on an access=private road
# is not private to a bicycle. A value the table does not know, such as yes, is not private.
BICYCLE_PRIVATE_RULE = b'  kv["private"] = any_in(private, kv["bicycle"] or kv["vehicle"] or kv["access"]) or "false"\n'
BICYCLE_NO_THROUGH_RULE = (b'  kv["no_thru_traffic"] = any_in(no_thru_traffic, kv["bicycle"] or kv["vehicle"] or '
                           b'kv["access"]) or "false"\n')
NAME_RULE = b'  kv["name"] = kv["name"]\n  kv["name:en"] = kv["name:en"]\n'
# Lua reads a name byte by byte, so a script is told by the first byte of its letters in UTF-8: 206 to 224
# and 227 to 237 are U+0380 to U+0FFF and U+3000 to U+DFFF, Greek, Cyrillic, Hebrew, Arabic, the Indic scripts,
# Thai, kana, Han and Hangul among them. 225 is U+1000 to U+1FFF, where Georgian, Khmer and Greek's accented
# letters are, and Vietnamese's Latin letters (second byte 184 to 187), which do not count. Latin letters with
# marks (195 to 201), marks on their own (204, 205) and punctuation such as a curly apostrophe (226) do not
# count either. A Latin word is two ASCII letters in a row, so the G of G15 is none.
_OTHER_SCRIPT = (b'%s:find("[\\206-\\224\\227-\\237]")', b'%s:find("\\225[\\128-\\179\\188-\\191]")')
_LATIN_WORD = b'%s:find("[A-Za-z][A-Za-z]")'
ENGLISH_NAME_RULE = (
    NAME_RULE
    + b'  do\n'
    + b'    local name = kv["name"]\n'
    + b'    if name and not ' + _LATIN_WORD % b"name" + b' and\n'
    + b'       (' + _OTHER_SCRIPT[0] % b"name" + b' or ' + _OTHER_SCRIPT[1] % b"name" + b') then\n'
    + b'      for _, key in ipairs({"name:en", "int_name"}) do\n'
    + b'        local latin = kv[key]\n'
    + b'        if latin and ' + _LATIN_WORD % b"latin" + b' and\n'
    + b'           not ' + _OTHER_SCRIPT[0] % b"latin" + b' and not ' + _OTHER_SCRIPT[1] % b"latin" + b' then\n'
    + b'          kv["name"] = name .. ";" .. latin\n'
    + b'          break\n'
    + b'        end\n'
    + b'      end\n'
    + b'    end\n'
    + b'  end\n')

# What the manifest records of each change, and the image's lines it replaces.
BICYCLE_PRIVATE = "a way, gate or bollard is private by its bicycle, vehicle or access tag, the first it has"
ENGLISH_NAMES = "a street named in another script alone also carries its name:en, or else its int_name"
ALL_BRIDGES = "every bridge value but no, false and 0 is a bridge"
CHANGES = {
    BICYCLE_PRIVATE: ((PRIVATE_WAY_RULE, BICYCLE_PRIVATE_RULE), (NO_THROUGH_RULE, BICYCLE_NO_THROUGH_RULE),
                      (PRIVATE_NODE_RULE, BICYCLE_PRIVATE_RULE)),
    ENGLISH_NAMES: ((NAME_RULE, ENGLISH_NAME_RULE),),
    ALL_BRIDGES: ((BRIDGE_RULE, ALL_BRIDGES_RULE),),
}
# What the changed rules must answer: (function, the tags of a way or node, the field read, its value).
CASES = {
    BICYCLE_PRIVATE: (
        ("ways_proc", {"highway": "residential"}, "private", "false"),
        # Closed to private cars, open to bicycles: Rua do Arsenal in Lisbon, a limited-traffic zone,
        # Rue du Louvre in Paris, Borgo San Iacopo in Florence.
        ("ways_proc", {"highway": "residential", "motor_vehicle": "private", "psv": "designated"}, "private", "false"),
        ("ways_proc", {"highway": "residential", "motorcar": "permit"}, "private", "false"),
        ("ways_proc", {"highway": "residential", "motor_vehicle": "destination;permit"}, "private", "false"),
        ("ways_proc", {"highway": "pedestrian", "motor_vehicle": "destination", "bicycle": "yes"}, "private", "false"),
        # The most specific tag decides alone.
        ("ways_proc", {"highway": "service", "access": "private", "bicycle": "yes"}, "private", "false"),
        ("ways_proc", {"highway": "residential", "vehicle": "destination", "bicycle": "yes"}, "private", "false"),
        ("ways_proc", {"highway": "residential", "bicycle": "destination"}, "private", "true"),
        # Private to everyone, or to every vehicle: the mark stays.
        ("ways_proc", {"highway": "service", "access": "private"}, "private", "true"),
        ("ways_proc", {"highway": "service", "access": "customers"}, "private", "true"),
        ("ways_proc", {"highway": "residential", "access": "destination"}, "private", "true"),
        ("ways_proc", {"highway": "residential", "vehicle": "destination"}, "private", "true"),
        ("ways_proc", {"highway": "residential", "access": "private", "motor_vehicle": "yes"}, "private", "true"),
        # The second mark, no through traffic: Via della Ninna in Florence is access=permit, bicycle=yes.
        ("ways_proc", {"highway": "pedestrian", "access": "permit", "bicycle": "yes"}, "private", "false"),
        ("ways_proc", {"highway": "pedestrian", "access": "permit", "bicycle": "yes"}, "no_thru_traffic", "false"),
        ("ways_proc", {"highway": "residential", "motor_vehicle": "destination"}, "no_thru_traffic", "false"),
        ("ways_proc", {"highway": "residential", "access": "destination"}, "no_thru_traffic", "true"),
        ("ways_proc", {"highway": "residential", "vehicle": "destination"}, "no_thru_traffic", "true"),
        ("ways_proc", {"highway": "residential", "bicycle": "destination"}, "no_thru_traffic", "true"),
        ("nodes_proc", {"barrier": "bollard"}, "private", "false"),
        ("nodes_proc", {"barrier": "bollard", "motor_vehicle": "private"}, "private", "false"),
        ("nodes_proc", {"barrier": "gate", "motor_vehicle": "permit", "bicycle": "yes"}, "private", "false"),
        ("nodes_proc", {"barrier": "gate", "access": "private", "bicycle": "yes"}, "private", "false"),
        ("nodes_proc", {"barrier": "gate", "access": "private"}, "private", "true"),
        ("nodes_proc", {"barrier": "gate", "bicycle": "private"}, "private", "true"),
    ),
    ENGLISH_NAMES: (
        # One name, in another script: the English name is added, or else the international one.
        ("ways_proc", {"highway": "residential", "name": "شارع اليمامة", "name:en": "Al Yamamah Street"}, "name",
         "شارع اليمامة;Al Yamamah Street"),
        ("ways_proc", {"highway": "residential", "name": "Ερμού", "int_name": "Ermou"}, "name", "Ερμού;Ermou"),
        ("ways_proc", {"highway": "residential", "name": "Тверская улица", "name:en": "Tverskaya Street",
                       "int_name": "Tverskaya ulitsa"}, "name", "Тверская улица;Tverskaya Street"),
        ("ways_proc", {"highway": "residential", "name": "中山路", "name:en": "中山路", "int_name": "Zhongshan Road"},
         "name", "中山路;Zhongshan Road"),
        ("ways_proc", {"highway": "residential", "name": "ถนนสุขุมวิท", "name:en": "Sukhumvit Road"}, "name",
         "ถนนสุขุมวิท;Sukhumvit Road"),
        ("ways_proc", {"highway": "residential", "name": "테헤란로", "name:en": "Teheran-ro"}, "name",
         "테헤란로;Teheran-ro"),
        ("ways_proc", {"highway": "residential", "name": "さくら通り", "name:en": "Sakura-dori"}, "name",
         "さくら通り;Sakura-dori"),
        ("ways_proc", {"highway": "residential", "name": "რუსთაველის გამზირი", "name:en": "Rustaveli Avenue"}, "name",
         "რუსთაველის გამზირი;Rustaveli Avenue"),
        # A road number is no Latin word.
        ("ways_proc", {"highway": "motorway", "name": "G15沈海高速", "name:en": "G15 Shenhai Expressway"}, "name",
         "G15沈海高速;G15 Shenhai Expressway"),
        # Nothing to add, or nothing a rider of Latin script could read.
        ("ways_proc", {"highway": "residential", "name": "شارع اليمامة", "name:ar": "شارع اليمامة"}, "name",
         "شارع اليمامة"),
        ("ways_proc", {"highway": "residential", "name": "中山路", "name:en": "中山路"}, "name", "中山路"),
        ("ways_proc", {"highway": "residential", "name": "中山路", "name:en": "中山路 Zhongshan Road"}, "name",
         "中山路"),
        ("ways_proc", {"highway": "residential", "name:en": "Al Yamamah Street"}, "name", "nil"),
        # A name in Latin script stays alone, with its marks, in Vietnamese and with a curly apostrophe; so
        # does a name that is in two scripts already.
        ("ways_proc", {"highway": "residential", "name": "Main Street", "name:en": "Main St"}, "name", "Main Street"),
        ("ways_proc", {"highway": "residential", "name": "Václavské náměstí", "name:en": "Wenceslas Square"}, "name",
         "Václavské náměstí"),
        ("ways_proc", {"highway": "residential", "name": "Đường Nguyễn Huệ", "name:en": "Nguyen Hue Street"}, "name",
         "Đường Nguyễn Huệ"),
        ("ways_proc", {"highway": "residential", "name": "Ấ", "name:en": "Street A"}, "name", "Ấ"),
        ("ways_proc", {"highway": "residential", "name": "É’Ö 12", "name:en": "Street 12"}, "name", "É’Ö 12"),
        ("ways_proc", {"highway": "residential", "name": "海輝道 Hoi Fai Road", "name:en": "Hoi Fai Road"}, "name",
         "海輝道 Hoi Fai Road"),
        ("ways_proc", {"highway": "residential", "name": "Rue 12 زنقة", "name:en": "Street 12"}, "name",
         "Rue 12 زنقة"),
    ),
    ALL_BRIDGES: (
        ("ways_proc", {"highway": "residential"}, "bridge", "false"),
        ("ways_proc", {"highway": "residential", "bridge": "yes"}, "bridge", "true"),
        ("ways_proc", {"highway": "residential", "bridge": "movable"}, "bridge", "true"),
        ("ways_proc", {"highway": "residential", "bridge": "viaduct"}, "bridge", "true"),
        ("ways_proc", {"highway": "residential", "bridge": "no"}, "bridge", "false"),
        ("ways_proc", {"highway": "residential", "bridge": "0"}, "bridge", "false"),
    ),
}


def rules(all_bridges=False):
    """The changes a build makes, as the manifest names them."""
    return [BICYCLE_PRIVATE, ENGLISH_NAMES, ALL_BRIDGES] if all_bridges else [BICYCLE_PRIVATE, ENGLISH_NAMES]


def embedded_lua(binary):
    """The rules as the binary holds them: one NUL-terminated string."""
    at = binary.find(BRIDGE_RULE)
    if at < 0:
        raise ValueError("the binary holds no graph.lua with the known bridge rule")
    return binary[binary.rfind(b"\0", 0, at) + 1:binary.index(b"\0", at)]


def changed_lua(binary, all_bridges=False, expected_sha256=None):
    expected_sha256 = expected_sha256 or GRAPH_LUA_SHA256
    lua = embedded_lua(binary)
    found = hashlib.sha256(lua).hexdigest()
    if found != expected_sha256:
        raise ValueError(f"graph.lua is {found}, not the {expected_sha256} these changes were written for")
    for rule in rules(all_bridges):
        for image, changed in CHANGES[rule]:
            if lua.count(image) != 1:
                raise ValueError(f"graph.lua holds the image's lines for \"{rule}\" {lua.count(image)} times, "
                                 "not once")
            lua = lua.replace(image, changed)
    return lua


def lua_answers(lua, cases):
    """What the rules answer for each case, read with the LuaJIT the image's Valhalla links."""
    name = ctypes.util.find_library("luajit-5.1")
    if name is None:
        raise ValueError("no LuaJIT library here to check the changed rules with")
    library = ctypes.CDLL(name)
    library.luaL_newstate.restype = ctypes.c_void_p
    library.luaL_openlibs.argtypes = [ctypes.c_void_p]
    library.luaL_loadbuffer.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_size_t, ctypes.c_char_p]
    library.lua_pcall.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.c_int, ctypes.c_int]
    library.lua_tolstring.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.c_void_p]
    library.lua_tolstring.restype = ctypes.c_char_p
    library.lua_close.argtypes = [ctypes.c_void_p]
    calls = []
    for function, tags, field, _ in cases:
        table = ", ".join(f'["{key}"] = "{value}"' for key, value in tags.items())
        calls.append(f'do local _, kv = {function}({{{table}}}, {len(tags)})\n'
                     f'answers[#answers + 1] = tostring(kv and kv["{field}"]) end\n')
    chunk = lua + b"\nlocal answers = {}\n" + "".join(calls).encode() + b'return table.concat(answers, "\\n")\n'
    state = library.luaL_newstate()
    try:
        library.luaL_openlibs(state)
        if library.luaL_loadbuffer(state, chunk, len(chunk), b"graph.lua") or library.lua_pcall(state, 0, 1, 0):
            raise ValueError(f"the changed rules do not run: {library.lua_tolstring(state, -1, None).decode()}")
        return library.lua_tolstring(state, -1, None).decode().split("\n")
    finally:
        library.lua_close(state)


def check(lua, all_bridges=False):
    """Stop unless the changed rules answer every case of the changes made."""
    cases = [case for rule in rules(all_bridges) for case in CASES[rule]]
    answers = lua_answers(lua, cases)
    if len(answers) != len(cases):
        raise ValueError(f"the changed rules answered {len(answers)} of {len(cases)} cases")
    wrong = [f"{function} {tags} gives {field}={answer}, not {expected}"
             for (function, tags, field, expected), answer in zip(cases, answers) if answer != expected]
    if wrong:
        raise ValueError("the changed rules do not answer as graph_lua.py says: " + "; ".join(wrong))
    return len(cases)


def main():
    parser = argparse.ArgumentParser(description="Write the image's tagging rules out, changed for a bicycle graph")
    parser.add_argument("binary", type=Path, metavar="VALHALLA_BUILD_TILES")
    parser.add_argument("out", type=Path, metavar="OUT", help="A new file")
    parser.add_argument("--all-bridges", action="store_true", help="For a graph graded with a terrain model")
    args = parser.parse_args()
    lua = changed_lua(args.binary.read_bytes(), args.all_bridges)
    checked = check(lua, args.all_bridges)
    with open(args.out, "xb") as stream:
        stream.write(lua)
    print(f"graph.lua with {len(rules(args.all_bridges))} changes ({'; '.join(rules(args.all_bridges))}), "
          f"{checked} cases checked: {len(lua)} bytes, sha256 {hashlib.sha256(lua).hexdigest()}", flush=True)


if __name__ == "__main__":
    main()
