#!/bin/bash
set -euo pipefail

# OpenStreetMap uses the WGS84 spatial reference system
# Most tiled web maps (such as the standard OSM maps and Google Maps) use this Mercator projection.
# WGS84 (EPSG 4326) => Mercator (EPSG 3857)

# First download the big pbf file of your area and store it in /pbf Check: https://download.geofabrik.de/

# Uncomment to clip the big pbf file to a reduced area. Adjust the clip_xxx.geojson clipping area -> check: http://geojson.io
# osmium extract --strategy=smart -p /conf/clip_area.geojson /pbf/spain-latest.osm.pbf -o /maps/clipped.pbf


# Extract the lines and polygons from the clipped pbf file
if [ "$#" -lt 6 ]; then
    echo "Invalid arguments."
    echo " Usage:"
    echo "      $0 <min_lon> <min_lat> <max_lon> <max_lat> <pbf input file> <output file name> [--renderer-format 1|2|3|4|5] [source index manifest] [scope plan] [relation retry count] [closure plan]"
    echo ""
    exit 1
fi

min_lon="$1"
min_lat="$2"
max_lon="$3"
max_lat="$4"
source_pbf="$5"
output_prefix="$6"
shift 6

renderer_format=1
if [ "${1:-}" = "--renderer-format" ]; then
    if [ "$#" -lt 2 ]; then
        echo "Missing renderer format."
        exit 1
    fi
    renderer_format="$2"
    shift 2
fi
case "$renderer_format" in
    1|2|3|4|5) ;;
    *)
        echo "Invalid renderer format."
        exit 1
        ;;
esac
if [ "$#" -ne 0 ] && [ "$#" -ne 3 ] && [ "$#" -ne 4 ]; then
    echo "Invalid selected-area arguments."
    exit 1
fi

rm -f "${output_prefix}_lines.geojson"
rm -f "${output_prefix}_polygons.geojson"
rm -f "${output_prefix}_points.geojson"
rm -f "${output_prefix}_building_relations.json"
rm -f "${output_prefix}_relation_outers.geojson"
rm -f "${output_prefix}_relation_outers.osm.pbf"
rm -f "${output_prefix}_repaired.osm.pbf"
# GDAL spills large node tables to its temporary directory, which defaults to the
# current one. Keep them with this conversion's own output.
CPL_TMPDIR="$(cd "$(dirname "$output_prefix")" && pwd)"
export CPL_TMPDIR

# ogr2ogr can report an error, write a partial or empty layer, and still exit 0
# (for example when the temporary directory is full or read-only). Such a layer
# must never become a map without its roads. Only GEOS complaints about one
# feature's geometry are tolerated; they do not end the read.
convert_layer() {
    local messages="${output_prefix}_ogr_messages.txt" status=0
    ogr2ogr "$@" 2>"$messages" || status=$?
    cat "$messages" >&2
    if [ "$status" -ne 0 ]; then
        exit "$status"
    fi
    if awk '/^ERROR / && !/^ERROR [0-9]+: (TopologyException|IllegalArgumentException):/ { found = 1 }
            END { exit !found }' "$messages"; then
        echo "GDAL reported an error but exited successfully; refusing an incomplete layer." >&2
        exit 1
    fi
    rm -f "$messages"
}

ogr_options=(--config OGR_INTERLEAVED_READING YES)
if [ "$#" -eq 3 ]; then
    # Selected mode has already bounded the PBF and rehydrated the exact source-index
    # relation closure. Expose even tagless required member ways so strict relation
    # handling can recover their geometry instead of depending on ordinary OSM tags.
    selected_osm_config="$(cd "$(dirname "$0")/../conf" && pwd)/osmconf-selected-building-closure.ini"
    ogr_options+=(--config OSM_CONFIG_FILE "$selected_osm_config")
fi
if [ "$#" -eq 4 ]; then
    ogr_options+=(--config OSM_CONFIG_FILE "$(cd "$(dirname "$0")/../conf" && pwd)/osmconf-selected-building-closure.ini")
fi
if [ "$#" -ge 3 ]; then
    # GDAL ignores a multipolygon with a missing way completely. Where the source
    # itself lacks only a hole, continue with a copy that no longer lists it. The
    # closure audit below reads the same copy as GDAL.
    python "$(dirname "$0")/repair_incomplete_relations.py" "$source_pbf" "$1" \
        "${output_prefix}_repaired.osm.pbf"
    if [ -s "${output_prefix}_repaired.osm.pbf" ]; then
        source_pbf="${output_prefix}_repaired.osm.pbf"
    fi
fi
convert_layer "${ogr_options[@]}" -t_srs EPSG:3857 -spat "$min_lon" "$min_lat" "$max_lon" "$max_lat" "${output_prefix}_lines.geojson" "$source_pbf" lines
convert_layer "${ogr_options[@]}" -t_srs EPSG:3857 -spat "$min_lon" "$min_lat" "$max_lon" "$max_lat" "${output_prefix}_polygons.geojson" "$source_pbf" multipolygons
if [ "$renderer_format" -eq 5 ]; then
    convert_layer "${ogr_options[@]}" -t_srs EPSG:3857 -spat "$min_lon" "$min_lat" "$max_lon" "$max_lat" "${output_prefix}_points.geojson" "$source_pbf" points
fi
if [ "$#" -eq 3 ]; then
    python "$(dirname "$0")/extract_building_relations.py" "$source_pbf" "${output_prefix}_building_relations.json" \
        --source-index-manifest "$1" --scope-plan "$2" --relation-retry-count "$3"
elif [ "$#" -eq 4 ]; then
    python "$(dirname "$0")/extract_building_relations.py" "$source_pbf" "${output_prefix}_building_relations.json" \
        --source-index-manifest "$1" --scope-plan "$2" --relation-retry-count "$3" \
        --closure-plan "$4"
else
    python "$(dirname "$0")/extract_building_relations.py" "$source_pbf" "${output_prefix}_building_relations.json"
fi
# GDAL never reports a closed area on its own while it is an outer of an
# assembled multipolygon or boundary relation. Convert the listed candidates from
# a relation-free copy with the same options; extract_features.py restores what
# GDAL's output really lost.
python "$(dirname "$0")/convert_relation_outers.py" "$source_pbf" \
    "${output_prefix}_building_relations.json" "${output_prefix}_relation_outers.osm.pbf"
if [ -s "${output_prefix}_relation_outers.osm.pbf" ]; then
    convert_layer "${ogr_options[@]}" -t_srs EPSG:3857 -spat "$min_lon" "$min_lat" "$max_lon" "$max_lat" \
        "${output_prefix}_relation_outers.geojson" "${output_prefix}_relation_outers.osm.pbf" multipolygons
    rm -f "${output_prefix}_relation_outers.osm.pbf"
fi
rm -f "${output_prefix}_repaired.osm.pbf"
