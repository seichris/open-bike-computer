#pragma once

#include "mapBlockFormat.hpp"
#include "mapBuildingPages.hpp"
#include "mapFontAssetFormat.hpp"
#include "mapPoiIndex.hpp"
#include "mapTerrain.hpp"

#include <string>

#include "../../ble_navigation/firmware_diagnostics_config.hpp"

namespace map_renderer_format {

inline bool isFontAssetPath(const std::string &path) {
  static constexpr const char *suffix = "/assets/street-labels.fma";
  const size_t suffixBytes = std::char_traits<char>::length(suffix);
  return path.size() >= suffixBytes &&
         path.compare(path.size() - suffixBytes, suffixBytes, suffix) == 0;
}

inline bool isBuildingPagesPath(const std::string &path) {
  return path.size() >= 4 && path.compare(path.size() - 4, 4, ".fmd") == 0;
}

inline bool isPoiIndexPath(const std::string &path) {
  static constexpr const char *suffix = "/assets/nearby-pois.fpi";
  const size_t suffixBytes = std::char_traits<char>::length(suffix);
  return path.size() >= suffixBytes &&
         path.compare(path.size() - suffixBytes, suffixBytes, suffix) == 0;
}

class StreamValidator {
public:
  explicit StreamValidator(const std::string &path)
      : terrain_(path.size() >= 4 &&
                 (path.compare(path.size() - 4, 4, ".fme") == 0 ||
                  path.compare(path.size() - 4, 4, ".fmh") == 0)),
        terrainValidator_(path.size() >= 4 &&
                          path.compare(path.size() - 4, 4, ".fmh") == 0),
        fontAsset_(isFontAssetPath(path)),
        poiIndex_(isPoiIndexPath(path)),
        buildingPages_(isBuildingPagesPath(path)),
        blockValidator_((fontAsset_ || poiIndex_ || buildingPages_)
                            ? std::string()
                            : path) {}

  bool feed(const uint8_t *data, size_t size) {
    if (buildingPages_)
      return MAP_BUILDING_PAGES_RUNTIME_ENABLED &&
             pagesValidator_.feed(data, size);
    if (terrain_)
      return terrainValidator_.feed(data, size);
    return fontAsset_ ? fontValidator_.feed(data, size)
                      : (poiIndex_ ? poiValidator_.feed(data, size)
                                   : blockValidator_.feed(data, size));
  }

  bool finish() {
    if (buildingPages_)
      return MAP_BUILDING_PAGES_RUNTIME_ENABLED && pagesValidator_.finish();
    if (terrain_) return terrainValidator_.finish();
    return fontAsset_ ? fontValidator_.finish()
                      : (poiIndex_ ? poiValidator_.finish()
                                   : blockValidator_.finish());
  }

  bool failed() const {
    if (buildingPages_)
      return !MAP_BUILDING_PAGES_RUNTIME_ENABLED || pagesValidator_.failed();
    if (terrain_) return terrainValidator_.failed();
    return fontAsset_ ? fontValidator_.failed()
                      : (poiIndex_ ? poiValidator_.failed()
                                   : blockValidator_.failed());
  }

private:
  bool terrain_ = false;
  map_terrain::StreamValidator terrainValidator_;
  bool fontAsset_ = false;
  bool poiIndex_ = false;
  bool buildingPages_ = false;
  map_block_format::StreamValidator blockValidator_;
  map_building_pages::StreamValidator pagesValidator_;
  map_font_asset_format::StreamValidator fontValidator_;
  map_poi_index::StreamValidator poiValidator_;
};

} // namespace map_renderer_format
