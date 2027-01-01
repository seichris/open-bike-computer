#include "map_transfer.hpp"
#include "map_file_io.hpp"
#include "../ble_navigation/map_profile_protocol.hpp"
#include "map_operation_journal.hpp"
#include "map_selection_anchor.hpp"
#include "map_activation_workspace.hpp"
#include "../maps/src/mapRendererFileValidator.hpp"
#include "../maps/src/mapFontAsset.hpp"
#include "../maps/src/mapBlockFormat.hpp"
#include "../maps/src/mapPoiIndex.hpp"

#if defined(ESP_PLATFORM)
#include <esp_heap_caps.h>
#include "../ride_diagnostics/ride_diagnostics_storage_policy.hpp"
#endif

#include <algorithm>
#include <array>
#include <cctype>
#include <cerrno>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <dirent.h>
#include <fcntl.h>
#include <limits>
#include <memory>
#include <mutex>
#include <optional>
#include <string_view>
#include <sys/stat.h>
#include <unistd.h>
#include <utility>

namespace map_transfer {
namespace {

struct DirectoryCloser { void operator()(DIR *dir) const noexcept { ::closedir(dir); } };
using FileHandle = descriptor_file::File;

struct ActivationOperationWorkspace {
  MapOperationStorage storage;
  operation::Store store;
  ActivationOperationWorkspace(const std::string &root, const std::string &device)
      : storage(root), store(storage, device) {}
};

// Everything validateLabelContracts keeps while it reads a map's blocks,
// building pages and indexes. Its size is fixed, whatever the map holds.
struct LabelContractWorkspace {
  Sha256Hasher digest;
  std::array<uint8_t, 16U * 1024U> buffer;
  map_block_format::LabelReferences references;
  std::optional<map_font_asset_format::StreamValidator> font;
  std::optional<map_block_format::StreamValidator> block;
  std::optional<map_building_pages::StreamValidator> pages;
};

bool isBlockFile(const ManifestFile &file) {
  return file.path.size() >= 4 &&
         file.path.compare(file.path.size() - 4, 4, ".fmb") == 0;
}

constexpr const char *kVectMapPrefix = "VECTMAP/";
constexpr const char *kActiveMapFile = "/VECTMAP/active-map.json";
constexpr const char *kActivationTransactionFile =
    "/VECTMAP/.activation-transaction.json";
constexpr size_t kActivationTransactionBytes = 4096;
// A contour-enabled target 5 map replacing another exceeds 2 KiB.
constexpr size_t kActiveMapBytes = 4096;
constexpr const char *kPendingArchiveActivationFile =
    "/VECTMAP/.pending-archive-activation";
constexpr const char *kPendingStreamActivationFile =
    "/VECTMAP/.pending-stream-activation.json";
constexpr const char *kInstalledManifestFile = ".manifest.json";
constexpr const char *kInstalledReceiptFile = ".verified.sha256";
// Marker names come from map_root_state.hpp, which also decides which copies
// of a marker count; readers use rootMarkers()/rootMarkerPresent().
constexpr const char *kStreamConsumedFile = root_state::fileName(root_state::Marker::Consumed);
constexpr const char *kStreamCheckpointFile = ".stream-checkpoint";
constexpr const char *kStreamInstallingFile = root_state::fileName(root_state::Marker::Installing);
// Completed library evidence preserved while a same-content operation owns the
// root between promotion and its terminal result.
constexpr const char *kLibraryRetainedFile = root_state::fileName(root_state::Marker::LibraryRetained);
constexpr const char *kManualSelectionIntentFile =
    "/VECTMAP/.library-selection-intent.json";
// Last complete map list, so a restart can list the maps in one card read.
// A hint only: see resumeMapLibrary().
constexpr const char *kLibraryIndexFile = "/VECTMAP/.library-index.jsonl";
constexpr size_t kMaxLibraryIndexBytes = 64 * 1024;
constexpr const char *kRendererValidationReceiptPrefix = "renderer-v1:";
// Large city packs can contain several thousand map files; their hash manifest
// is currently about 1 MB for 5,500 entries. Keep a firm upper bound while
// allowing those production packs to validate in PSRAM-backed builds.
constexpr size_t kMaxManifestBytes = 2 * 1024 * 1024;
constexpr uint32_t kZipLocalHeaderSignature = 0x04034b50;
constexpr uint32_t kZipCentralHeaderSignature = 0x02014b50;
constexpr uint32_t kZipEndSignature = 0x06054b50;

// Keep the low-level error across unwinding and cleanup, isolated from
// concurrent readers even when they use the same installer.
thread_local int lastReadError = 0;

// Bounded sustained-read-failure state across fresh MapTransferInstaller
// instances. One-shot and two-shot transient I/O errors fail closed with zero
// filesystem mutations; the third consecutive identical error on the same root
// and target enables bounded, evidence-preserving recovery.
constexpr uint8_t kSustainedReadFailureThreshold = 3;
constexpr size_t kMaxSustainedReadFailureEntries = 16;

struct SustainedReadFailureEntry {
  std::string storageRoot;
  uint8_t kind = 0;
  std::string target;
  int errorNumber = 0;
  uint8_t count = 0;
  uint64_t lastTouched = 0;
};

struct SustainedReadFailureTable {
  std::mutex mutex;
  std::array<SustainedReadFailureEntry, kMaxSustainedReadFailureEntries> entries{};
  uint64_t clock = 0;
};

static SustainedReadFailureTable &sustainedReadFailureTable() {
  static SustainedReadFailureTable table;
  return table;
}

static bool isMapBlockPath(std::string_view path) {
  if (path.size() < 4)
    return false;
  const auto extension = path.substr(path.size() - 4);
// Terrain sidecars remain authenticated on production, which ignores their rendering.
  // Building pages are admitted only where the renderer can draw them.
  return extension == ".fme" || extension == ".fmh" || extension == ".fmb" ||
         extension == ".fmp" ||
         (MAP_BUILDING_PAGES_RUNTIME_ENABLED && extension == ".fmd");
}

static bool isFontAssetPath(const std::string &path,
                            const std::string &mapId) {
  return path == std::string(kVectMapPrefix) + mapId +
                     "/assets/street-labels.fma";
}

static uint16_t readLe16(const uint8_t *data) {
  return static_cast<uint16_t>(data[0]) | (static_cast<uint16_t>(data[1]) << 8);
}

static uint32_t readLe32(const uint8_t *data) {
  return static_cast<uint32_t>(data[0]) |
         (static_cast<uint32_t>(data[1]) << 8) |
         (static_cast<uint32_t>(data[2]) << 16) |
         (static_cast<uint32_t>(data[3]) << 24);
}

static std::string joinPath(const std::string &a, std::string_view b) {
  if (a.empty())
    return std::string(b);
  if (b.empty())
    return a;
  std::string result=a;
  if (result.back()!='/') result.push_back('/');
  if (b.front()=='/') b.remove_prefix(1);
  result.append(b.data(),b.size());
  return result;
}

static std::string dirnameOf(const std::string &path) {
  size_t slash = path.find_last_of('/');
  if (slash == std::string::npos)
    return "";
  if (slash == 0)
    return "/";
  return path.substr(0, slash);
}

static std::string jsonEscape(const std::string &value) {
  std::string out;
  out.reserve(value.size() + 8);
  for (char c : value) {
    if (c == '"' || c == '\\') {
      out.push_back('\\');
      out.push_back(c);
    } else if (c == '\n') {
      out += "\\n";
    } else if (c == '\r') {
      out += "\\r";
    } else {
      out.push_back(c);
    }
  }
  return out;
}

static bool startsWith(const std::string &value, std::string_view prefix) {
  return value.size() >= prefix.size() &&
         value.compare(0, prefix.size(), prefix.data(),prefix.size()) == 0;
}

static size_t jsonKeyPosition(const std::string &json,std::string_view key) {
  if (key.empty()) return json.find("\"\"");
  size_t position=json.find(key.data(),0,key.size());
  while (position!=std::string::npos) {
    size_t colon=position+key.size()+1;
    while (colon<json.size() && std::isspace(static_cast<unsigned char>(json[colon]))) ++colon;
    // Only a quoted name followed by a colon is a key. A string value that
    // equals one, such as a user's map display name, is skipped.
    if (position!=0 && json[position-1]=='"' && position+key.size()<json.size() &&
        json[position+key.size()]=='"' && colon<json.size() && json[colon]==':') return position-1;
    position=json.find(key.data(),position+1,key.size());
  }
  return std::string::npos;
}

static std::string jsonStringValue(const std::string &json,
                                   std::string_view key) {
  size_t pos = jsonKeyPosition(json,key);
  if (pos == std::string::npos)
    return "";
  pos = json.find(':', pos + key.size()+2);
  if (pos == std::string::npos)
    return "";
  pos = json.find('"', pos + 1);
  if (pos == std::string::npos)
    return "";
  std::string out;
  bool escaped = false;
  for (size_t i = pos + 1; i < json.size(); i++) {
    char c = json[i];
    if (escaped) {
      out.push_back(c);
      escaped = false;
      continue;
    }
    if (c == '\\') {
      escaped = true;
      continue;
    }
    if (c == '"')
      return out;
    out.push_back(c);
  }
  return "";
}

static int hexValue(char value) {
  if (value >= '0' && value <= '9')
    return value - '0';
  if (value >= 'a' && value <= 'f')
    return value - 'a' + 10;
  if (value >= 'A' && value <= 'F')
    return value - 'A' + 10;
  return -1;
}

static bool appendUtf8(uint32_t codePoint, std::string &output) {
  if (codePoint <= 0x7f) {
    output.push_back(static_cast<char>(codePoint));
  } else if (codePoint <= 0x7ff) {
    output.push_back(static_cast<char>(0xc0 | (codePoint >> 6)));
    output.push_back(static_cast<char>(0x80 | (codePoint & 0x3f)));
  } else if (codePoint <= 0xffff) {
    if (codePoint >= 0xd800 && codePoint <= 0xdfff)
      return false;
    output.push_back(static_cast<char>(0xe0 | (codePoint >> 12)));
    output.push_back(static_cast<char>(0x80 | ((codePoint >> 6) & 0x3f)));
    output.push_back(static_cast<char>(0x80 | (codePoint & 0x3f)));
  } else if (codePoint <= 0x10ffff) {
    output.push_back(static_cast<char>(0xf0 | (codePoint >> 18)));
    output.push_back(static_cast<char>(0x80 | ((codePoint >> 12) & 0x3f)));
    output.push_back(static_cast<char>(0x80 | ((codePoint >> 6) & 0x3f)));
    output.push_back(static_cast<char>(0x80 | (codePoint & 0x3f)));
  } else {
    return false;
  }
  return true;
}

static bool validUtf8(const std::string &value) {
  for (size_t index = 0; index < value.size();) {
    const uint8_t first = static_cast<uint8_t>(value[index]);
    size_t continuationCount = 0;
    uint8_t secondMinimum = 0x80;
    uint8_t secondMaximum = 0xbf;
    if (first <= 0x7f) {
      index++;
      continue;
    } else if (first >= 0xc2 && first <= 0xdf) {
      continuationCount = 1;
    } else if (first == 0xe0) {
      continuationCount = 2;
      secondMinimum = 0xa0;
    } else if (first >= 0xe1 && first <= 0xec) {
      continuationCount = 2;
    } else if (first == 0xed) {
      continuationCount = 2;
      secondMaximum = 0x9f;
    } else if (first >= 0xee && first <= 0xef) {
      continuationCount = 2;
    } else if (first == 0xf0) {
      continuationCount = 3;
      secondMinimum = 0x90;
    } else if (first >= 0xf1 && first <= 0xf3) {
      continuationCount = 3;
    } else if (first == 0xf4) {
      continuationCount = 3;
      secondMaximum = 0x8f;
    } else {
      return false;
    }
    if (index + continuationCount >= value.size())
      return false;
    const uint8_t second = static_cast<uint8_t>(value[index + 1]);
    if (second < secondMinimum || second > secondMaximum)
      return false;
    if (first == 0xc2 && second >= 0x80 && second <= 0x9f)
      return false;
    for (size_t offset = 2; offset <= continuationCount; ++offset) {
      const uint8_t continuation =
          static_cast<uint8_t>(value[index + offset]);
      if (continuation < 0x80 || continuation > 0xbf)
        return false;
    }
    index += continuationCount + 1;
  }
  return true;
}

static bool readUnicodeEscape(const std::string &json, size_t &cursor,
                              uint16_t &value) {
  if (cursor + 4 > json.size())
    return false;
  value = 0;
  for (size_t index = 0; index < 4; ++index) {
    const int digit = hexValue(json[cursor + index]);
    if (digit < 0)
      return false;
    value = static_cast<uint16_t>((value << 4) | digit);
  }
  cursor += 4;
  return true;
}

static std::string jsonPresentationStringValue(const std::string &json,
                                               const std::string &key) {
  constexpr size_t kMaximumDisplayNameBytes = 240;
  const std::string needle = "\"" + key + "\"";
  size_t cursor = json.find(needle);
  if (cursor == std::string::npos)
    return "";
  cursor = json.find(':', cursor + needle.size());
  if (cursor == std::string::npos)
    return "";
  cursor++;
  while (cursor < json.size() &&
         std::isspace(static_cast<unsigned char>(json[cursor])) != 0)
    cursor++;
  if (cursor >= json.size() || json[cursor++] != '"')
    return "";

  std::string output;
  output.reserve(80);
  while (cursor < json.size()) {
    const unsigned char character =
        static_cast<unsigned char>(json[cursor++]);
    if (character == '"') {
      return !output.empty() && output.size() <= kMaximumDisplayNameBytes &&
                     validUtf8(output)
                 ? output
                 : std::string();
    }
    if (character < 0x20 || character == 0x7f)
      return "";
    if (character != '\\') {
      output.push_back(static_cast<char>(character));
    } else {
      if (cursor >= json.size())
        return "";
      const char escaped = json[cursor++];
      if (escaped == '"' || escaped == '\\' || escaped == '/') {
        output.push_back(escaped);
      } else if (escaped == 'u') {
        uint16_t first = 0;
        if (!readUnicodeEscape(json, cursor, first) || first < 0x20 ||
            (first >= 0x7f && first <= 0x9f))
          return "";
        uint32_t codePoint = first;
        if (first >= 0xd800 && first <= 0xdbff) {
          if (cursor + 2 > json.size() || json[cursor] != '\\' ||
              json[cursor + 1] != 'u')
            return "";
          cursor += 2;
          uint16_t second = 0;
          if (!readUnicodeEscape(json, cursor, second) || second < 0xdc00 ||
              second > 0xdfff)
            return "";
          codePoint = 0x10000u +
                      ((static_cast<uint32_t>(first) - 0xd800u) << 10) +
                      (static_cast<uint32_t>(second) - 0xdc00u);
        } else if (first >= 0xdc00 && first <= 0xdfff) {
          return "";
        }
        if (!appendUtf8(codePoint, output))
          return "";
      } else {
        // Escaped controls are not valid display-name content.
        return "";
      }
    }
    if (output.size() > kMaximumDisplayNameBytes)
      return "";
  }
  return "";
}

static bool jsonNumberArray4(const std::string &json, const std::string &key,
                             std::array<double, 4> &values, bool &found) {
  found = false;
  const std::string needle = "\"" + key + "\"";
  size_t cursor = json.find(needle);
  if (cursor == std::string::npos)
    return false;
  found = true;
  cursor = json.find(':', cursor + needle.size());
  if (cursor == std::string::npos)
    return false;
  cursor++;
  while (cursor < json.size() &&
         std::isspace(static_cast<unsigned char>(json[cursor])) != 0)
    cursor++;
  if (cursor >= json.size() || json[cursor++] != '[')
    return false;
  for (size_t index = 0; index < values.size(); ++index) {
    while (cursor < json.size() &&
           std::isspace(static_cast<unsigned char>(json[cursor])) != 0)
      cursor++;
    if (cursor >= json.size())
      return false;
    errno = 0;
    char *end = nullptr;
    const char *start = json.c_str() + cursor;
    const double parsed = std::strtod(start, &end);
    if (end == start || errno == ERANGE || !std::isfinite(parsed))
      return false;
    cursor = static_cast<size_t>(end - json.c_str());
    values[index] = parsed;
    while (cursor < json.size() &&
           std::isspace(static_cast<unsigned char>(json[cursor])) != 0)
      cursor++;
    const char expected = index + 1 == values.size() ? ']' : ',';
    if (cursor >= json.size() || json[cursor++] != expected)
      return false;
  }
  return true;
}

static bool boundsE7Valid(const std::array<int32_t, 4> &bounds) {
  return bounds[0] >= -1800000000 && bounds[0] <= 1800000000 &&
         bounds[2] >= -1800000000 && bounds[2] <= 1800000000 &&
         bounds[1] >= -900000000 && bounds[1] <= 900000000 &&
         bounds[3] >= -900000000 && bounds[3] <= 900000000 &&
         bounds[0] < bounds[2] && bounds[1] < bounds[3];
}

static bool jsonPresentationBoundsE7(const std::string &json,
                                     std::array<int32_t, 4> &bounds) {
  std::array<double, 4> values = {};
  bool found = false;
  if (jsonNumberArray4(json, "boundsE7", values, found)) {
    for (size_t index = 0; index < values.size(); ++index) {
      if (values[index] != std::trunc(values[index]) ||
          values[index] < std::numeric_limits<int32_t>::min() ||
          values[index] > std::numeric_limits<int32_t>::max())
        return false;
      bounds[index] = static_cast<int32_t>(values[index]);
    }
    return boundsE7Valid(bounds);
  }
  if (found)
    return false;

  if (!jsonNumberArray4(json, "bounds", values, found))
    return false;
  for (size_t index = 0; index < values.size(); ++index) {
    const double scaled = values[index] * 10000000.0;
    if (!std::isfinite(scaled) ||
        scaled < std::numeric_limits<int32_t>::min() ||
        scaled > std::numeric_limits<int32_t>::max())
      return false;
    bounds[index] = static_cast<int32_t>(std::llround(scaled));
  }
  return boundsE7Valid(bounds);
}

static uint64_t jsonUintValue(const std::string &json, std::string_view key) {
  size_t pos = jsonKeyPosition(json,key);
  if (pos == std::string::npos)
    return 0;
  pos = json.find(':', pos + key.size()+2);
  if (pos == std::string::npos)
    return 0;
  pos++;
  while (pos < json.size() && (json[pos] == ' ' || json[pos] == '\n' ||
                               json[pos] == '\t' || json[pos] == '\r')) {
    pos++;
  }
  uint64_t value = 0;
  while (pos < json.size() && json[pos] >= '0' && json[pos] <= '9') {
    value = value * 10 + static_cast<uint64_t>(json[pos] - '0');
    pos++;
  }
  return value;
}

static std::string jsonObjectValue(const std::string &json,
                                   const std::string &key) {
  size_t cursor = jsonKeyPosition(json, key);
  if (cursor == std::string::npos)
    return {};
  cursor = json.find('{', cursor + key.size() + 2);
  if (cursor == std::string::npos)
    return {};
  const size_t start = cursor;
  size_t depth = 0;
  bool inString = false;
  bool escaped = false;
  for (; cursor < json.size(); ++cursor) {
    const char value = json[cursor];
    if (escaped) {
      escaped = false;
      continue;
    }
    if (inString && value == '\\') {
      escaped = true;
      continue;
    }
    if (value == '"') {
      inString = !inString;
      continue;
    }
    if (inString)
      continue;
    if (value == '{')
      ++depth;
    else if (value == '}' && --depth == 0)
      return json.substr(start, cursor - start + 1U);
  }
  return {};
}

static std::vector<std::string>
jsonStringArrayValue(const std::string &json, const std::string &key,
                     bool *valid = nullptr) {
  if (valid != nullptr)
    *valid = false;
  std::vector<std::string> values;
  size_t cursor = jsonKeyPosition(json, key);
  if (cursor == std::string::npos)
    return values;
  cursor = json.find('[', cursor + key.size() + 2);
  if (cursor == std::string::npos)
    return values;
  cursor++;
  bool requireValue = false;
  while (cursor < json.size()) {
    while (cursor < json.size() &&
           std::isspace(static_cast<unsigned char>(json[cursor])) != 0)
      cursor++;
    if (cursor < json.size() && json[cursor] == ']') {
      if (requireValue)
        return {};
      if (valid != nullptr)
        *valid = true;
      return values;
    }
    if (cursor >= json.size())
      return {};
    if (json[cursor++] != '"')
      return {};
    std::string value;
    bool complete = false;
    while (cursor < json.size()) {
      const char character = json[cursor++];
      if (character == '"') {
        complete = true;
        break;
      }
      if (character == '\\' ||
          static_cast<unsigned char>(character) < 0x20)
        return {};
      value.push_back(character);
    }
    if (!complete)
      return {};
    values.push_back(value);
    while (cursor < json.size() &&
           std::isspace(static_cast<unsigned char>(json[cursor])) != 0)
      cursor++;
    if (cursor < json.size() && json[cursor] == ',') {
      cursor++;
      requireValue = true;
      continue;
    }
    requireValue = false;
    if (cursor >= json.size() || json[cursor] != ']')
      return {};
  }
  return {};
}

static bool safeLanguageTag(const std::string &value) {
  if (value.size() < 2 || value.size() > 35)
    return false;
  size_t subtagStart = 0;
  size_t subtagIndex = 0;
  while (subtagStart < value.size()) {
    const size_t separator = value.find('-', subtagStart);
    const size_t subtagEnd =
        separator == std::string::npos ? value.size() : separator;
    const size_t subtagLength = subtagEnd - subtagStart;
    if (subtagLength == 0 || subtagLength > 8)
      return false;
    for (size_t index = subtagStart; index < subtagEnd; ++index) {
      const unsigned char character = value[index];
      if ((subtagIndex == 0 && !std::islower(character)) ||
          (subtagIndex == 0 && !std::isalpha(character)) ||
          (subtagIndex != 0 && !std::isalnum(character)))
        return false;
    }
    if (subtagIndex == 0 && subtagLength < 2)
      return false;
    if (separator == std::string::npos)
      return true;
    subtagStart = separator + 1;
    subtagIndex++;
    if (subtagIndex >= 4)
      return false;
  }
  return false;
}

static bool isHexSha256(const std::string &value);

static void fillTargetMetadata(const MapManifest &manifest,
                               MapTargetMetadata &target) {
  target.renderer = manifest.renderer;
  target.formatVersion = manifest.formatVersion;
  target.labelProfileVersion = manifest.labelProfileVersion;
  target.labelLanguages = manifest.labelLanguages;
  target.internationalFallback = manifest.internationalFallback;
  target.buildingProfileVersion = manifest.buildingProfileVersion;
  target.poiProfileVersion = manifest.poiProfileVersion;
  target.poiIndexProfileVersion = manifest.poiIndexProfileVersion;
  target.poiRecordCount = manifest.poiRecordCount;
  target.contoursIncluded = manifest.contoursIncluded;
  target.poiIndexSha256.clear();
  for (const ManifestFile &file : manifest.files)
    if (file.path == std::string(kVectMapPrefix) + manifest.mapId +
                         "/assets/nearby-pois.fpi")
      target.poiIndexSha256 = file.sha256;
  target.topographyProfileVersion = manifest.topographyProfileVersion;
  target.topographyQualityMode = manifest.contourQualityMode;
  target.contourMinorIntervalM = manifest.contourMinorIntervalM;
  target.contourIndexIntervalM = manifest.contourIndexIntervalM;
  target.contourRecordCount = manifest.contourRecordCount;
  target.contourNoDataMillionths = manifest.contourNoDataMillionths;
  target.topographySourcePolicySha256 =
      manifest.topographySourcePolicySha256;
}

static MapTargetMetadata targetMetadata(const MapManifest &manifest) {
  MapTargetMetadata target;
  fillTargetMetadata(manifest, target);
  return target;
}

static bool targetMetadataEmpty(const MapTargetMetadata &target) {
  return target.renderer.empty() && target.formatVersion == 0 &&
         target.labelProfileVersion == 0 && target.labelLanguages.empty() &&
         target.internationalFallback.empty() &&
         target.buildingProfileVersion == 0 &&
         target.poiProfileVersion == 0 &&
         target.poiIndexProfileVersion == 0 &&
         target.poiRecordCount == 0 && !target.contoursIncluded &&
         target.poiIndexSha256.empty() &&
         target.topographyProfileVersion == 0 &&
         target.topographyQualityMode.empty() &&
         target.contourMinorIntervalM == 0 &&
         target.contourIndexIntervalM == 0 &&
         target.contourRecordCount == 0 &&
         target.contourNoDataMillionths == 0 &&
         target.topographySourcePolicySha256.empty();
}

static bool targetMetadataValid(const MapTargetMetadata &target) {
  if (targetMetadataEmpty(target))
    return true;
  if (target.renderer != "esp32-fmb" ||
      (target.formatVersion != 1 && target.formatVersion != 2 &&
       target.formatVersion != 3 && target.formatVersion != 4 &&
       target.formatVersion != 5)) {
    return false;
  }
  if (target.formatVersion == 1) {
    return target.labelProfileVersion == 0 &&
           target.labelLanguages.empty() &&
           target.internationalFallback.empty() &&
           target.buildingProfileVersion == 0 &&
           target.poiProfileVersion == 0 &&
           target.poiIndexProfileVersion == 0 &&
           target.poiRecordCount == 0 && !target.contoursIncluded &&
           target.poiIndexSha256.empty() &&
           target.topographyProfileVersion == 0 &&
           target.topographyQualityMode.empty() &&
           target.contourMinorIntervalM == 0 &&
           target.contourIndexIntervalM == 0 &&
           target.contourRecordCount == 0 &&
           target.contourNoDataMillionths == 0 &&
           target.topographySourcePolicySha256.empty();
  }
  if (target.labelProfileVersion != 1 ||
      target.labelLanguages.size() > 3 ||
      !safeLanguageTag(target.internationalFallback) ||
      !std::all_of(target.labelLanguages.begin(),
                   target.labelLanguages.end(), safeLanguageTag)) {
    return false;
  }
  for (size_t index = 0; index < target.labelLanguages.size(); ++index) {
    for (size_t other = index + 1; other < target.labelLanguages.size();
         ++other) {
      if (target.labelLanguages[index] == target.labelLanguages[other])
        return false;
    }
  }
  const bool buildingsValid =
      (target.formatVersion >= 3)
          ? target.buildingProfileVersion == 1
          : target.buildingProfileVersion == 0;
  const bool contourIntervalsValid =
      (target.contourMinorIntervalM == 20 &&
       target.contourIndexIntervalM == 100) ||
      (target.contourMinorIntervalM == 50 &&
       target.contourIndexIntervalM == 250);
  const bool topographyValid = (target.formatVersion == 4 ||
                                (target.formatVersion == 5 &&
                                 target.contoursIncluded))
      ? target.topographyProfileVersion == 1 && contourIntervalsValid &&
            (target.topographyQualityMode == "standard-20m-v1" ||
             target.topographyQualityMode == "coarse-50m-v1") &&
            target.contourNoDataMillionths <= 1000000 &&
            isHexSha256(target.topographySourcePolicySha256)
      : target.topographyProfileVersion == 0 &&
            target.topographyQualityMode.empty() &&
            target.contourMinorIntervalM == 0 &&
            target.contourIndexIntervalM == 0 &&
            target.contourRecordCount == 0 &&
            target.contourNoDataMillionths == 0 &&
            target.topographySourcePolicySha256.empty();
  const bool poiValid = target.formatVersion == 5
      ? target.poiProfileVersion == 1 &&
            target.poiIndexProfileVersion == 1 &&
            isHexSha256(target.poiIndexSha256)
      : target.poiProfileVersion == 0 &&
            target.poiIndexProfileVersion == 0 &&
            target.poiRecordCount == 0 && !target.contoursIncluded &&
            target.poiIndexSha256.empty();
  return buildingsValid && topographyValid && poiValid;
}

static bool targetMetadataMatches(const MapTargetMetadata &left,
                                  const MapTargetMetadata &right) {
  return left.renderer == right.renderer &&
         left.formatVersion == right.formatVersion &&
         left.labelProfileVersion == right.labelProfileVersion &&
         left.labelLanguages == right.labelLanguages &&
         left.internationalFallback == right.internationalFallback &&
         left.buildingProfileVersion == right.buildingProfileVersion &&
         left.poiProfileVersion == right.poiProfileVersion &&
         left.poiIndexProfileVersion == right.poiIndexProfileVersion &&
         left.poiRecordCount == right.poiRecordCount &&
         left.contoursIncluded == right.contoursIncluded &&
         left.poiIndexSha256 == right.poiIndexSha256 &&
         left.topographyProfileVersion == right.topographyProfileVersion &&
         left.topographyQualityMode == right.topographyQualityMode &&
         left.contourMinorIntervalM == right.contourMinorIntervalM &&
         left.contourIndexIntervalM == right.contourIndexIntervalM &&
         left.contourRecordCount == right.contourRecordCount &&
         left.contourNoDataMillionths == right.contourNoDataMillionths &&
         left.topographySourcePolicySha256 ==
             right.topographySourcePolicySha256;
}

static __attribute__((noinline)) MapTargetMetadata targetMetadataFromJson(const std::string &json,
                                                const std::string &prefix,
                                                bool *valid = nullptr) {
  MapTargetMetadata target;
  const auto key = [&](const char *name) {
    if (!prefix.empty())
      return prefix + name;
    std::string value = name;
    value.front() = static_cast<char>(std::tolower(value.front()));
    return value;
  };
  const std::string rendererKey = key("Renderer");
  const std::string formatKey = key("FormatVersion");
  const std::string profileKey = key("LabelProfileVersion");
  const std::string languagesKey = key("LabelLanguages");
  const std::string fallbackKey = key("InternationalFallback");
  const std::string buildingProfileKey = key("BuildingProfileVersion");
  const std::string poiProfileKey = key("PoiProfileVersion");
  const std::string poiIndexProfileKey = key("PoiIndexProfileVersion");
  const std::string poiRecordCountKey = key("PoiRecordCount");
  const std::string contoursIncludedKey = key("ContoursIncluded");
  const std::string poiIndexShaKey = key("PoiIndexSha256");
  const std::string topographyProfileKey = key("TopographyProfileVersion");
  const std::string topographyQualityKey = key("TopographyQualityMode");
  const std::string contourMinorIntervalKey = key("ContourMinorIntervalM");
  const std::string contourIndexIntervalKey = key("ContourIndexIntervalM");
  const std::string contourRecordCountKey = key("ContourRecordCount");
  const std::string contourNoDataKey = key("ContourNoDataMillionths");
  const std::string sourcePolicyKey = key("TopographySourcePolicySha256");
  const auto hasKey = [&](const std::string &name) {
    return json.find("\"" + name + "\"") != std::string::npos;
  };
  target.renderer = jsonStringValue(json, rendererKey);
  const uint64_t formatVersion = jsonUintValue(json, formatKey);
  const uint64_t labelProfileVersion = jsonUintValue(json, profileKey);
  target.formatVersion = static_cast<uint32_t>(formatVersion);
  target.labelProfileVersion = static_cast<uint32_t>(labelProfileVersion);
  bool languagesValid = false;
  target.labelLanguages =
      jsonStringArrayValue(json, languagesKey, &languagesValid);
  target.internationalFallback =
      jsonStringValue(json, fallbackKey);
  const uint64_t buildingProfileVersion =
      jsonUintValue(json, buildingProfileKey);
  target.buildingProfileVersion =
      static_cast<uint32_t>(buildingProfileVersion);
  const uint64_t poiProfileVersion = jsonUintValue(json, poiProfileKey);
  const uint64_t poiIndexProfileVersion =
      jsonUintValue(json, poiIndexProfileKey);
  const uint64_t poiRecordCount = jsonUintValue(json, poiRecordCountKey);
  const uint64_t contoursIncluded = jsonUintValue(json, contoursIncludedKey);
  target.poiProfileVersion = static_cast<uint32_t>(poiProfileVersion);
  target.poiIndexProfileVersion =
      static_cast<uint32_t>(poiIndexProfileVersion);
  target.poiRecordCount = static_cast<uint32_t>(poiRecordCount);
  target.contoursIncluded = contoursIncluded == 1;
  target.poiIndexSha256 = jsonStringValue(json, poiIndexShaKey);
  const uint64_t topographyProfileVersion =
      jsonUintValue(json, topographyProfileKey);
  target.topographyProfileVersion =
      static_cast<uint32_t>(topographyProfileVersion);
  target.topographyQualityMode =
      jsonStringValue(json, topographyQualityKey);
  const uint64_t contourMinorIntervalM =
      jsonUintValue(json, contourMinorIntervalKey);
  target.contourMinorIntervalM =
      static_cast<uint32_t>(contourMinorIntervalM);
  const uint64_t contourIndexIntervalM =
      jsonUintValue(json, contourIndexIntervalKey);
  target.contourIndexIntervalM =
      static_cast<uint32_t>(contourIndexIntervalM);
  const uint64_t contourRecordCount =
      jsonUintValue(json, contourRecordCountKey);
  target.contourRecordCount = static_cast<uint32_t>(contourRecordCount);
  const uint64_t contourNoDataMillionths =
      jsonUintValue(json, contourNoDataKey);
  target.contourNoDataMillionths =
      static_cast<uint32_t>(contourNoDataMillionths);
  target.topographySourcePolicySha256 =
      jsonStringValue(json, sourcePolicyKey);
  const bool metadataPresent =
      hasKey(rendererKey) || hasKey(formatKey) || hasKey(profileKey) ||
      hasKey(languagesKey) || hasKey(fallbackKey) ||
      hasKey(buildingProfileKey) || hasKey(poiProfileKey) ||
      hasKey(poiIndexProfileKey) || hasKey(poiRecordCountKey) ||
      hasKey(contoursIncludedKey) || hasKey(poiIndexShaKey) ||
      hasKey(topographyProfileKey) ||
      hasKey(topographyQualityKey) || hasKey(contourMinorIntervalKey) ||
      hasKey(contourIndexIntervalKey) || hasKey(contourRecordCountKey) ||
      hasKey(contourNoDataKey) || hasKey(sourcePolicyKey);
  if (valid != nullptr) {
    *valid = (!metadataPresent || languagesValid) &&
             formatVersion <= UINT32_MAX &&
             labelProfileVersion <= UINT32_MAX &&
             buildingProfileVersion <= UINT32_MAX &&
             poiProfileVersion <= UINT32_MAX &&
             poiIndexProfileVersion <= UINT32_MAX &&
             poiRecordCount <= UINT32_MAX &&
             contoursIncluded <= 1 &&
             topographyProfileVersion <= UINT32_MAX &&
             contourMinorIntervalM <= UINT32_MAX &&
             contourIndexIntervalM <= UINT32_MAX &&
             contourRecordCount <= UINT32_MAX &&
             contourNoDataMillionths <= UINT32_MAX;
  }
  return target;
}

// Appends ,"<key>": with an unprefixed key's first letter lower-cased. In-place
// appends keep this hot serializer free of string temporaries.
static void appendMetadataKey(std::string &json, const std::string &prefix,
                              const char *name) {
  json += ",\"";
  if (prefix.empty()) {
    json += static_cast<char>(std::tolower(name[0]));
    json += name + 1;
  } else {
    json += prefix;
    json += name;
  }
  json += "\":";
}

static void appendMetadataNumber(std::string &json, const std::string &prefix,
                                 const char *name, uint32_t value) {
  appendMetadataKey(json, prefix, name);
  json += std::to_string(value);
}

static void appendMetadataText(std::string &json, const std::string &prefix,
                               const char *name, const std::string &value) {
  appendMetadataKey(json, prefix, name);
  json += '"';
  json += jsonEscape(value);
  json += '"';
}

static std::string targetMetadataJson(const MapTargetMetadata &target,
                                      const std::string &prefix) {
  if (targetMetadataEmpty(target))
    return "";
  std::string json;
  appendMetadataText(json, prefix, "Renderer", target.renderer);
  appendMetadataNumber(json, prefix, "FormatVersion", target.formatVersion);
  appendMetadataNumber(json, prefix, "LabelProfileVersion",
                       target.labelProfileVersion);
  appendMetadataKey(json, prefix, "LabelLanguages");
  json += '[';
  for (size_t index = 0; index < target.labelLanguages.size(); ++index) {
    if (index != 0)
      json += ',';
    json += '"';
    json += jsonEscape(target.labelLanguages[index]);
    json += '"';
  }
  json += ']';
  appendMetadataText(json, prefix, "InternationalFallback",
                     target.internationalFallback);
  appendMetadataNumber(json, prefix, "BuildingProfileVersion",
                       target.buildingProfileVersion);
  if (target.formatVersion == 5) {
    appendMetadataNumber(json, prefix, "PoiProfileVersion",
                         target.poiProfileVersion);
    appendMetadataNumber(json, prefix, "PoiIndexProfileVersion",
                         target.poiIndexProfileVersion);
    appendMetadataNumber(json, prefix, "PoiRecordCount", target.poiRecordCount);
    appendMetadataNumber(json, prefix, "ContoursIncluded",
                         target.contoursIncluded ? 1 : 0);
    appendMetadataText(json, prefix, "PoiIndexSha256", target.poiIndexSha256);
  }
  if (target.formatVersion == 4 ||
      (target.formatVersion == 5 && target.contoursIncluded)) {
    appendMetadataNumber(json, prefix, "TopographyProfileVersion",
                         target.topographyProfileVersion);
    appendMetadataText(json, prefix, "TopographyQualityMode",
                       target.topographyQualityMode);
    appendMetadataNumber(json, prefix, "ContourMinorIntervalM",
                         target.contourMinorIntervalM);
    appendMetadataNumber(json, prefix, "ContourIndexIntervalM",
                         target.contourIndexIntervalM);
    appendMetadataNumber(json, prefix, "ContourRecordCount",
                         target.contourRecordCount);
    appendMetadataNumber(json, prefix, "ContourNoDataMillionths",
                         target.contourNoDataMillionths);
    appendMetadataText(json, prefix, "TopographySourcePolicySha256",
                       target.topographySourcePolicySha256);
  }
  return json;
}

static void appendJsonString(std::string &body, const char *key, const std::string &value) {
  body += ",\"";
  body += key;
  body += "\":\"";
  body += jsonEscape(value);
  body += '"';
}

// Bound serialization temporaries independently of selection/recovery frames.
static __attribute__((noinline)) std::string streamActivationTransaction(
    const ReadyStreamMap &ready, const MapTargetMetadata &target,
    const ActiveMapSelection &previous, const char *phase, bool retained = false) {
  std::string body = "{\"protocolVersion\":2";
  if (retained) {
    appendJsonString(body, "phase", phase);
    body += ",\"retainedSelection\":1";
  }
  appendJsonString(body, "operationID", ready.operationID);
  appendJsonString(body, "sessionId", ready.sessionId);
  appendJsonString(body, "mapId", ready.mapId);
  appendJsonString(body, "root", ready.root);
  body += targetMetadataJson(target, "");
  appendJsonString(body, "manifestReceipt", ready.manifestReceipt);
  appendJsonString(body, "signedManifestReceipt", ready.signedManifestReceipt);
  appendJsonString(body, "previousMapId", retained ? previous.previousMapId : previous.mapId);
  appendJsonString(body, "previousSessionId", retained ? previous.previousSessionId : previous.sessionId);
  appendJsonString(body, "previousRoot", retained ? previous.previousRoot : previous.root);
  body += targetMetadataJson(retained ? previous.previousTarget : previous.target, "previous");
  appendJsonString(body, "previousManifestReceipt", retained ? previous.previousManifestReceipt : previous.manifestReceipt);
  appendJsonString(body, "previousSignedManifestReceipt", retained ? previous.previousSignedManifestReceipt : previous.signedManifestReceipt);
  if (!retained) appendJsonString(body, "phase", phase);
  body += "}\n";
  return body;
}

// Each successful step ends between top-level objects in the files array.
// Retain a position into the input, never a second copy of the entire array.
class FileObjectCursor {
public:
  explicit FileObjectCursor(const std::string &json) : json_(json) {
    const auto files = json.find("\"files\"");
    const auto array = json.find('[', files);
    if (array != std::string::npos) position_ = array + 1;
  }

  bool next(size_t &offset, size_t &bytes) {
    int arrayDepth = 1, objectDepth = 0;
    bool inString = false, escaped = false;
    offset = std::string::npos;
    while (position_ < json_.size()) {
      const auto i = position_++;
      const char c = json_[i];
      if (escaped) {
        escaped = false;
      } else if (inString && c == '\\') {
        escaped = true;
      } else if (c == '"') {
        inString = !inString;
      } else if (!inString) {
        if (c == '[') {
          ++arrayDepth;
        } else if (c == ']') {
          if (--arrayDepth == 0) break;
        } else if (c == '{') {
          if (arrayDepth == 1 && objectDepth == 0) offset = i;
          ++objectDepth;
        } else if (c == '}') {
          --objectDepth;
          if (arrayDepth == 1 && objectDepth == 0 && offset != std::string::npos) {
            bytes = position_ - offset;
            return true;
          }
        }
      }
    }
    position_ = std::string::npos;
    return false;
  }

private:
  const std::string &json_;
  size_t position_ = std::string::npos;
};

static std::string publishPathFor(const std::string &manifestPath,
                                  const std::string &mapId) {
  const std::string mapPrefix = std::string(kVectMapPrefix) + mapId + "/";
  if (startsWith(manifestPath, mapPrefix)) {
    return std::string(kVectMapPrefix) + manifestPath.substr(mapPrefix.size());
  }
  return manifestPath;
}

static bool isHexSha256(const std::string &value) {
  if (value.size() != 64)
    return false;
  for (char c : value) {
    bool digit = c >= '0' && c <= '9';
    bool lower = c >= 'a' && c <= 'f';
    bool upper = c >= 'A' && c <= 'F';
    if (!digit && !lower && !upper)
      return false;
  }
  return true;
}

static bool hasHiddenPathComponent(const std::string &path) {
  return (!path.empty() && path.front() == '.') ||
         path.find("/.") != std::string::npos;
}

static uint32_t rotr(uint32_t value, uint32_t bits) {
  return (value >> bits) | (value << (32 - bits));
}

static const uint32_t kSha256RoundConstants[64] = {
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1,
    0x923f82a4, 0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3,
    0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786,
    0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147,
    0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
    0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
    0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a,
    0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
    0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2};

} // namespace

void Sha256Hasher::update(const uint8_t *data, size_t len) {
  totalLen_ += len;
  while (len > 0) {
    size_t n = std::min(len, block_.size() - blockLen_);
    memcpy(block_.data() + blockLen_, data, n);
    blockLen_ += n;
    data += n;
    len -= n;
    if (blockLen_ == block_.size()) {
      transform(block_.data());
      blockLen_ = 0;
    }
  }
}

std::string Sha256Hasher::finalHex() {
  uint64_t bitLen = totalLen_ * 8;
  uint8_t one = 0x80;
  update(&one, 1);
  uint8_t zero = 0;
  while (blockLen_ != 56)
    update(&zero, 1);
  uint8_t lengthBytes[8];
  for (int i = 0; i < 8; i++)
    lengthBytes[i] = static_cast<uint8_t>(bitLen >> (56 - (i * 8)));
  update(lengthBytes, sizeof(lengthBytes));

  static const char hex[] = "0123456789abcdef";
  std::string out;
  out.reserve(64);
  for (uint32_t word : h_) {
    for (int shift = 28; shift >= 0; shift -= 4)
      out.push_back(hex[(word >> shift) & 0x0F]);
  }
  return out;
}

void Sha256Hasher::transform(const uint8_t *chunk) {
  uint32_t w[64] = {};
  for (int i = 0; i < 16; i++) {
    size_t j = static_cast<size_t>(i) * 4;
    w[i] = (static_cast<uint32_t>(chunk[j]) << 24) |
           (static_cast<uint32_t>(chunk[j + 1]) << 16) |
           (static_cast<uint32_t>(chunk[j + 2]) << 8) |
           static_cast<uint32_t>(chunk[j + 3]);
  }
  for (int i = 16; i < 64; i++) {
    uint32_t s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3);
    uint32_t s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10);
    w[i] = w[i - 16] + s0 + w[i - 7] + s1;
  }

  uint32_t a = h_[0], b = h_[1], c = h_[2], d = h_[3];
  uint32_t e = h_[4], f = h_[5], g = h_[6], hh = h_[7];
  for (int i = 0; i < 64; i++) {
    uint32_t s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25);
    uint32_t ch = (e & f) ^ ((~e) & g);
    uint32_t temp1 = hh + s1 + ch + kSha256RoundConstants[i] + w[i];
    uint32_t s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22);
    uint32_t maj = (a & b) ^ (a & c) ^ (b & c);
    uint32_t temp2 = s0 + maj;
    hh = g;
    g = f;
    f = e;
    e = d + temp1;
    d = c;
    c = b;
    b = a;
    a = temp1 + temp2;
  }
  h_[0] += a;
  h_[1] += b;
  h_[2] += c;
  h_[3] += d;
  h_[4] += e;
  h_[5] += f;
  h_[6] += g;
  h_[7] += hh;
}

std::string sha256Hex(const uint8_t *data, size_t len) {
  Sha256Hasher sha;
  sha.update(data, len);
  return sha.finalHex();
}

void MapActivationState::setStatus(ActivationStatus status) {
  status_ = status;
  state_.status = activationStatusName(status);
}

ActivationBeginResult MapActivationState::begin(const std::string &sessionId,
                                                uint8_t totalSteps,
                                                uint32_t minimumSequence) {
  if (state_.running) {
    return state_.sessionId == sessionId ? ActivationBeginResult::AlreadyRunning
                                         : ActivationBeginResult::Busy;
  }
  if (status_ == ActivationStatus::Installed && state_.sessionId == sessionId) {
    return ActivationBeginResult::AlreadyInstalled;
  }
  // Copy before the first change. An allocation failure must not leave the
  // state running under the previous session: every retry of this one would
  // then see Busy until its attempts ran out.
  std::string session = sessionId;
  // Retry of this accepted session retains the first owner failure. A new
  // session or a completed attempt starts a separate diagnostic identity.
  if (state_.sessionId != sessionId || state_.terminalCode[0] != '\0') {
    state_.ownerRecoveryCode.fill(0);
    state_.terminalCode.fill(0);
  }
  state_.running = true;
  const uint32_t nextSequence =
      state_.sequence == UINT32_MAX ? UINT32_MAX : state_.sequence + 1;
  state_.sequence = std::max<uint32_t>(nextSequence, minimumSequence);
  if (state_.sequence == 0)
    state_.sequence = 1;
  setStatus(ActivationStatus::Activating);
  state_.sessionId = std::move(session);
  state_.mapId.clear();
  state_.step = 1;
  state_.totalSteps = std::max<uint8_t>(1, totalSteps);
  state_.progress = 0;
  state_.errorCode.clear();
  state_.errorMessage.clear();
  return ActivationBeginResult::Started;
}

void MapActivationState::updateProgress(const ActivationProgress &progress) {
  if (!state_.running)
    return;
  state_.step = std::max<uint8_t>(1, progress.step);
  state_.totalSteps = std::max<uint8_t>(state_.step, progress.totalSteps);
  if (progress.total == 0) {
    state_.progress = progress.completed > 0 ? 100 : 0;
  } else {
    state_.progress = static_cast<uint8_t>(
        std::min<uint64_t>(100, (progress.completed * 100) / progress.total));
  }
}

void MapActivationState::finish(ActivationStatus status, std::string mapId,
              std::string errorCode, std::string errorMessage) {
  state_.running = false;
  setStatus(status);
  state_.mapId = std::move(mapId);
  if (status == ActivationStatus::Installed) {
    state_.step = state_.totalSteps;
    state_.progress = 100;
  }
  state_.errorCode = std::move(errorCode);
  state_.errorMessage = std::move(errorMessage);
  if (status == ActivationStatus::Failed || status == ActivationStatus::Installed) {
    state_.terminalCode.fill(0);
    const auto &code = state_.errorCode.empty() ? state_.status : state_.errorCode;
    std::copy_n(code.data(), std::min(code.size(), state_.terminalCode.size() - 1),
                state_.terminalCode.data());
  }
}

void MapActivationState::rememberOwnerRecovery(const char *code) noexcept {
  if (!code || state_.ownerRecoveryCode[0] != '\0') return;
  for (size_t i = 0; i + 1 < state_.ownerRecoveryCode.size() && code[i]; ++i)
    state_.ownerRecoveryCode[i] = code[i];
}

bool MapActivationState::acceptsUploads() const { return !state_.running; }

MapActivationSnapshot MapActivationState::snapshot() const { return state_; }

std::string MapActivationState::json(bool compact) const {
  std::string body = std::string("{\"status\":\"") + jsonEscape(state_.status) +
                     "\",\"sequence\":" + std::to_string(state_.sequence);
  if (!state_.sessionId.empty())
    body += ",\"sessionId\":\"" + jsonEscape(state_.sessionId) + "\"";
  if (state_.step > 0) {
    body += ",\"step\":" + std::to_string(state_.step) +
            ",\"steps\":" + std::to_string(state_.totalSteps) +
            ",\"progress\":" + std::to_string(state_.progress);
  }
  if (!compact && !state_.mapId.empty())
    body += ",\"mapId\":\"" + jsonEscape(state_.mapId) + "\"";
  if (!state_.errorCode.empty()) {
    body += ",\"error\":{\"code\":\"" + jsonEscape(state_.errorCode) + "\"";
    if (!compact && !state_.errorMessage.empty())
      body += ",\"message\":\"" + jsonEscape(state_.errorMessage) + "\"";
    body += "}";
  }
  if (state_.ownerRecoveryCode[0])
    body += ",\"ownerRecoveryCode\":\"" + jsonEscape(state_.ownerRecoveryCode.data()) + "\"";
  if (state_.terminalCode[0])
    body += ",\"terminalCode\":\"" + jsonEscape(state_.terminalCode.data()) + "\"";
  body += "}";
  return body;
}

MapTransferInstaller::MapTransferInstaller(std::string storageRoot)
    : storageRoot_(std::move(storageRoot)) {
  if (!storageRoot_.empty() && storageRoot_.back() == '/')
    storageRoot_.pop_back();
}

InstallStatus
MapTransferInstaller::validateManifestText(const std::string &manifestText,
                                           MapManifest &manifest) const {
  manifest = MapManifest();
  if (manifestText.empty() || manifestText.size() > kMaxManifestBytes)
    return fail("manifest_size", "manifest size is invalid");

  ManifestSummary fields;
  FileCounts counts;
  auto status = readManifestFields(manifestText, manifest, fields);
  if (!status.ok) return status;
  status = appendManifestFiles(manifestText, manifest, counts);
  if (!status.ok) return status;
  return finishManifest(manifestText, manifest, fields, counts);
}

InstallStatus MapTransferInstaller::readManifestFields(
    const std::string &manifestText, MapManifest &manifest, ManifestSummary &fields) const {
  manifest.schemaVersion =
      static_cast<uint32_t>(jsonUintValue(manifestText, "schemaVersion"));
  manifest.mapId = jsonStringValue(manifestText, "mapId");
  manifest.displayName =
      jsonPresentationStringValue(manifestText, "displayName");
  manifest.hasBoundsE7 =
      jsonPresentationBoundsE7(manifestText, manifest.boundsE7);
  manifest.renderer = jsonStringValue(manifestText, "renderer");
  manifest.formatVersion =
      static_cast<uint32_t>(jsonUintValue(manifestText, "formatVersion"));
  manifest.labelProfileVersion = static_cast<uint32_t>(
      jsonUintValue(manifestText, "labelProfileVersion"));
  bool labelLanguagesValid = false;
  manifest.labelLanguages =
      jsonStringArrayValue(manifestText, "labelLanguages", &labelLanguagesValid);
  manifest.internationalFallback =
      jsonStringValue(manifestText, "internationalFallback");
  manifest.buildingProfileVersion = static_cast<uint32_t>(
      jsonUintValue(manifestText, "buildingProfileVersion"));
  manifest.topographyProfileVersion = static_cast<uint32_t>(
      jsonUintValue(manifestText, "topographyProfileVersion"));
  manifest.poiProfileVersion = static_cast<uint32_t>(
      jsonUintValue(manifestText, "poiProfileVersion"));
  manifest.poiIndexProfileVersion = static_cast<uint32_t>(
      jsonUintValue(manifestText, "poiIndexProfileVersion"));
  bool requestedFeaturesValid = false;
  manifest.requestedFeatures = jsonStringArrayValue(
      manifestText, "requestedFeatures", &requestedFeaturesValid);
  const std::string layers = jsonObjectValue(manifestText, "layers");
  const std::string contourLayer = jsonStringValue(layers, "contours");
  manifest.contoursIncluded = contourLayer == "included";
  const std::string buildingSummary =
      jsonObjectValue(manifestText, "buildings");
  const std::string poiSummary = jsonObjectValue(manifestText, "pois");
  manifest.buildingRecordCount = static_cast<uint32_t>(
      jsonUintValue(buildingSummary, "recordCount"));
  manifest.buildingProvenanceCounts[0] = static_cast<uint32_t>(
      jsonUintValue(buildingSummary, "explicitHeightCount"));
  manifest.buildingProvenanceCounts[1] = static_cast<uint32_t>(
      jsonUintValue(buildingSummary, "levelsHeightCount"));
  manifest.buildingProvenanceCounts[2] = static_cast<uint32_t>(
      jsonUintValue(buildingSummary, "inheritedHeightCount"));
  manifest.buildingProvenanceCounts[3] = static_cast<uint32_t>(
      jsonUintValue(buildingSummary, "localMedianHeightCount"));
  manifest.buildingProvenanceCounts[4] = static_cast<uint32_t>(
      jsonUintValue(buildingSummary, "classDefaultHeightCount"));
  manifest.poiRecordCount = static_cast<uint32_t>(
      jsonUintValue(poiSummary, "recordCount"));
  manifest.poiCategoryCounts[0] = static_cast<uint32_t>(
      jsonUintValue(poiSummary, "shopsCount"));
  manifest.poiCategoryCounts[1] = static_cast<uint32_t>(
      jsonUintValue(poiSummary, "restaurantsAndCafesCount"));
  manifest.poiCategoryCounts[2] = static_cast<uint32_t>(
      jsonUintValue(poiSummary, "publicToiletsCount"));
  manifest.poiCategoryCounts[3] = static_cast<uint32_t>(
      jsonUintValue(poiSummary, "gasStationsCount"));
  manifest.poiCategoryCounts[4] = static_cast<uint32_t>(
      jsonUintValue(poiSummary, "bicycleServicesCount"));
  const size_t topographyPosition = manifestText.find("\"topography\"");
  const std::string topographyText =
      topographyPosition == std::string::npos
          ? std::string()
          : manifestText.substr(topographyPosition);
  manifest.contourRecordCount = static_cast<uint32_t>(
      jsonUintValue(topographyText, "recordCount"));
  manifest.contourPointCount = static_cast<uint32_t>(
      jsonUintValue(topographyText, "pointCount"));
  manifest.contourMinorIntervalM = static_cast<uint32_t>(
      jsonUintValue(topographyText, "minorIntervalM"));
  manifest.contourIndexIntervalM = static_cast<uint32_t>(
      jsonUintValue(topographyText, "indexIntervalM"));
  manifest.contourNoDataMillionths = static_cast<uint32_t>(
      jsonUintValue(topographyText, "noDataMillionths"));
  manifest.contourQualityMode =
      jsonStringValue(topographyText, "qualityMode");
  manifest.topographySourcePolicySha256 =
      jsonStringValue(topographyText, "sourcePolicySha256");
  manifest.topographyIntermediateSha256 =
      jsonStringValue(topographyText, "intermediateSha256");
  manifest.topographyAttributionSha256 =
      jsonStringValue(topographyText, "attributionSha256");
  manifest.minimumFirmwareVersion =
      jsonStringValue(manifestText, "minFirmwareVersion");
  if (manifest.renderer.empty() && manifest.formatVersion == 0) {
    manifest.renderer = "esp32-fmb";
    manifest.formatVersion = 1;
  }
  if (manifest.schemaVersion != 1)
    return fail("manifest_schema", "unsupported manifest schema version");
  if (!safeMapId(manifest.mapId))
    return fail("manifest_map_id", "mapId contains unsafe characters");
#if !MAP_POIS_RUNTIME_ENABLED
  // Disabled firmware must reject target-5 maps instead of accepting a map
  // whose POI companion it cannot present or query.
  if (manifest.formatVersion == 5)
    return fail("manifest_target", "POI target disabled");
#endif

  fields.hasTopography = !topographyText.empty();
  fields.languagesValid = labelLanguagesValid;
  fields.featuresValid = requestedFeaturesValid;
  fields.contours = contourLayer;
  fields.layers = layers;
  fields.pois = poiSummary;
  return {true, "ok", ""};
}

InstallStatus MapTransferInstaller::appendManifestFiles(
    const std::string &manifestText, MapManifest &manifest, FileCounts &counts) const {
  uint32_t fontAssetCount = 0;
  uint32_t poiIndexCount = 0;
  uint32_t legacyTextBlockCount = 0;
  FileObjectCursor files(manifestText);
  auto counter = files;
  size_t offset = 0, bytes = 0, count = 0;
  while (counter.next(offset, bytes)) {
    // Every valid entry must contain at least its 64 hex digest characters.
    // Tiny, malformed objects must not amplify a 2 MiB input into a huge
    // reserve. Let normal validation below report the first field error.
    if (bytes < 64) break;
    ++count;
  }
  manifest.files.reserve(count);
  while (files.next(offset, bytes)) {
    const auto object = manifestText.substr(offset, bytes);
    ManifestFile file;
    file.path = jsonStringValue(object, "path");
    file.sha256 = jsonStringValue(object, "sha256");
    file.bytes = jsonUintValue(object, "bytes");
    file.publishPath = publishPathFor(file.path, manifest.mapId);
    const std::string mapPrefix =
        std::string(kVectMapPrefix) + manifest.mapId + "/";
    if (!safeRelativePath(file.path) || !safeRelativePath(file.publishPath))
      return fail("manifest_path", "manifest contains unsafe file path");
    if (!startsWith(file.path, mapPrefix) ||
        !startsWith(file.publishPath, kVectMapPrefix))
      return fail("manifest_path", "map files must live under VECTMAP/<mapId>");
    if (hasHiddenPathComponent(file.publishPath))
      return fail("manifest_path", "map files may not use hidden folders");
    if (file.publishPath == std::string(kActiveMapFile).substr(1))
      return fail("manifest_path", "manifest may not overwrite active map");
    const bool isFontAsset = isFontAssetPath(file.path, manifest.mapId);
    const bool isPoiIndex = file.path ==
        std::string(kVectMapPrefix) + manifest.mapId +
        "/assets/nearby-pois.fpi";
    if (file.path.size() >= 4 &&
        file.path.compare(file.path.size() - 4, 4, ".fme") == 0 &&
        (manifest.formatVersion != 4 || file.bytes != map_terrain::BYTES))
      return fail("manifest_terrain", "terrain requires renderer 4 and a complete grid");
    if (file.path.size() >= 4 &&
        file.path.compare(file.path.size() - 4, 4, ".fmh") == 0 &&
        (manifest.formatVersion != 4 || file.bytes != map_terrain::SHADE_BYTES))
      return fail("manifest_terrain", "fine hillshade requires renderer 4 and a complete grid");
    const bool isBlock = isMapBlockPath(file.path);
    const bool isBuildingPages = map_renderer_format::isBuildingPagesPath(file.path);
    if (!isBlock && !isFontAsset && !isPoiIndex)
      return fail("manifest_path", "manifest contains an unsupported map file");
    if (isBuildingPages &&
        (manifest.formatVersion < 3 || manifest.formatVersion > 5 ||
         manifest.files.empty() ||
         manifest.files.back().path !=
             file.path.substr(0, file.path.size() - 4) + ".fmb"))
      return fail("manifest_building_pages",
                  "building pages require their block in a 3D-building format");
    if (file.bytes == 0 ||
        file.bytes > (isFontAsset
                          ? map_font_asset_format::kMaximumFontAssetBytes
                          : (isPoiIndex ? map_poi_index::kMaximumBytes
                                        : (isBuildingPages
                                               ? map_building_pages::kMaximumFileBytes
                                               : map_block_format::kMaximumBlockBytes))))
      return fail("manifest_bytes", "map file byte count is invalid");
    if (!isHexSha256(file.sha256))
      return fail("manifest_sha256", "map file sha256 is invalid");
    // Copy to retain only the used string lengths, not parser growth capacity.
    manifest.files.push_back(file);
    if (isFontAsset)
      fontAssetCount++;
    if (isPoiIndex)
      poiIndexCount++;
    if (file.path.rfind(".fmp") == file.path.size() - 4)
      legacyTextBlockCount++;
  }
  counts.fonts += fontAssetCount;
  counts.indexes += poiIndexCount;
  counts.legacy += legacyTextBlockCount;
  return {true, "ok", ""};
}

InstallStatus MapTransferInstaller::finishManifest(
    const std::string &manifestText, MapManifest &manifest, const ManifestSummary &fields,
    const FileCounts &counts) const {
  const auto &layers = fields.layers;
  const auto &contourLayer = fields.contours;
  const auto &poiSummary = fields.pois;
  const auto labelLanguagesValid = fields.languagesValid;
  const auto requestedFeaturesValid = fields.featuresValid;
  const auto fontAssetCount = counts.fonts;
  const auto poiIndexCount = counts.indexes;
  const auto legacyTextBlockCount = counts.legacy;
  if (manifest.files.empty())
    return fail("manifest_files", "manifest contains no map files");
  if (manifest.renderer != "esp32-fmb" ||
      (manifest.formatVersion != 1 && manifest.formatVersion != 2 &&
       manifest.formatVersion != 3 && manifest.formatVersion != 4 &&
       manifest.formatVersion != 5))
    return fail("manifest_target", "manifest renderer target is unsupported");
  if (manifest.formatVersion == 5) {
    if (!map_nearby_coverage::decodeManifest(
            manifestText, manifest.nearbyCoverageBlocks))
      return fail("manifest_poi_coverage", "invalid coverage");
    for (const ManifestFile &file : manifest.files) {
      if (file.path.size() < 4 ||
          file.path.compare(file.path.size() - 4, 4, ".fmb") != 0)
        continue;
      int32_t x = 0, y = 0;
      if (!map_poi_index::blockFromPath(manifest.mapId, file.path, x, y) ||
          !map_nearby_coverage::contains(
              manifest.nearbyCoverageBlocks, {x, y}))
        return fail("manifest_poi_coverage", "block outside coverage");
    }
  } else if (jsonKeyPosition(manifestText, "nearbyCoverage") != std::string::npos) {
    return fail("manifest_poi_coverage", "coverage needs target 5");
  }
  if (((manifest.formatVersion == 2 || manifest.formatVersion == 3 ||
        manifest.formatVersion == 4 || manifest.formatVersion == 5) &&
       (fontAssetCount != 1 || legacyTextBlockCount != 0)) ||
      (manifest.formatVersion == 1 && fontAssetCount != 0) ||
      ((manifest.formatVersion == 5) != (poiIndexCount == 1)) ||
      poiIndexCount > 1)
    return fail("manifest_target", "manifest files do not match renderer target");
  if (manifest.formatVersion == 2 || manifest.formatVersion == 3 ||
      manifest.formatVersion == 4 || manifest.formatVersion == 5) {
    bool uniqueLanguages = true;
    for (size_t index = 0; index < manifest.labelLanguages.size(); ++index)
      for (size_t other = index + 1; other < manifest.labelLanguages.size(); ++other)
        if (manifest.labelLanguages[index] == manifest.labelLanguages[other])
          uniqueLanguages = false;
    if (manifest.labelProfileVersion != 1 ||
        !labelLanguagesValid ||
        manifest.labelLanguages.size() > 3 ||
        !uniqueLanguages ||
        !std::all_of(manifest.labelLanguages.begin(),
                     manifest.labelLanguages.end(), safeLanguageTag) ||
        !safeLanguageTag(manifest.internationalFallback))
      return fail("manifest_labels", "manifest label profile is invalid");
  } else if (manifest.labelProfileVersion != 0 ||
             !manifest.labelLanguages.empty() ||
             !manifest.internationalFallback.empty()) {
    return fail("manifest_labels", "legacy manifest contains label metadata");
  }
  uint64_t provenanceTotal = 0;
  for (uint32_t count : manifest.buildingProvenanceCounts)
    provenanceTotal += count;
  if (manifest.formatVersion >= 3) {
    if (manifest.buildingProfileVersion != 1 ||
        provenanceTotal != manifest.buildingRecordCount)
      return fail("manifest_buildings", "manifest building profile is invalid");
  } else if (manifest.buildingProfileVersion != 0 ||
             manifest.buildingRecordCount != 0 || provenanceTotal != 0) {
    return fail("manifest_buildings", "legacy manifest contains building metadata");
  }
  uint64_t poiTotal = 0;
  for (uint32_t count : manifest.poiCategoryCounts)
    poiTotal += count;
  if (manifest.formatVersion == 5) {
    static constexpr const char *kRequiredPoiSummaryKeys[] = {
        "recordCount", "shopsCount", "restaurantsAndCafesCount",
        "publicToiletsCount", "gasStationsCount", "bicycleServicesCount"};
    bool completePoiSummary = true;
    for (const char *key : kRequiredPoiSummaryKeys) {
      completePoiSummary =
          completePoiSummary &&
          poiSummary.find(std::string("\"") + key + "\"") !=
              std::string::npos;
    }
    const std::vector<std::string> required = {
        "3d-buildings", "map-pois", "street-labels"};
    const std::vector<std::string> combined = {
        "3d-buildings", "contours", "map-pois", "street-labels"};
    if (manifest.poiProfileVersion != 1 ||
        manifest.poiIndexProfileVersion != 1 ||
        !requestedFeaturesValid ||
        (manifest.requestedFeatures != required &&
         manifest.requestedFeatures != combined) ||
        layers.empty() ||
        (contourLayer != "included" && contourLayer != "not-included") ||
        manifest.contoursIncluded !=
            (manifest.requestedFeatures == combined) ||
        poiSummary.empty() || !completePoiSummary ||
        poiTotal != manifest.poiRecordCount)
      return fail("manifest_pois", "manifest POI profile is invalid");
  } else if (manifest.poiProfileVersion != 0 ||
             manifest.poiIndexProfileVersion != 0 ||
             !manifest.requestedFeatures.empty() ||
             manifest.poiRecordCount != 0 || poiTotal != 0 ||
             !poiSummary.empty() || !layers.empty()) {
    return fail("manifest_pois", "legacy POI metadata");
  }
  const bool contourIntervalsValid =
      (manifest.contourMinorIntervalM == 20 &&
       manifest.contourIndexIntervalM == 100) ||
      (manifest.contourMinorIntervalM == 50 &&
       manifest.contourIndexIntervalM == 250);
  if (manifest.formatVersion == 4 ||
      (manifest.formatVersion == 5 && manifest.contoursIncluded)) {
    if (manifest.topographyProfileVersion != 1 ||
        !contourIntervalsValid ||
        (manifest.contourQualityMode != "standard-20m-v1" &&
         manifest.contourQualityMode != "coarse-50m-v1") ||
        manifest.contourNoDataMillionths > 1000000 ||
        !isHexSha256(manifest.topographySourcePolicySha256) ||
        !isHexSha256(manifest.topographyIntermediateSha256) ||
        !isHexSha256(manifest.topographyAttributionSha256))
      return fail("manifest_topography", "manifest topography profile is invalid");
  } else if (manifest.topographyProfileVersion != 0 ||
             !manifest.contourQualityMode.empty() ||
             fields.hasTopography) {
    return fail("manifest_topography", "unexpected topography metadata");
  }
  return {true, "ok", ""};
}

InstallStatus
MapTransferInstaller::readStagedManifest(const std::string &sessionId,
                                         MapManifest &manifest) const {
  if (!safeId(sessionId))
    return fail("session_id", "session id contains unsafe characters");
  std::string manifestText;
  if (!readTextFile(joinPath(stagingRoot(sessionId), "manifest.json"),
                    manifestText, kMaxManifestBytes)) {
    return fail("manifest_missing", "staged manifest is missing");
  }
  return validateManifestText(manifestText, manifest);
}

InstallStatus MapTransferInstaller::validateStagedMap(
    const std::string &sessionId, MapManifest &manifest,
    const ActivationProgressCallback &onProgress) const {
  InstallStatus parsed = readStagedManifest(sessionId, manifest);
  if (!parsed.ok)
    return parsed;

  uint64_t completed = 0;
  const uint64_t total = manifest.files.size();
  if (onProgress)
    onProgress({3, 5, 0, total});
  for (const ManifestFile &file : manifest.files) {
    const std::string stagedPath = joinPath(stagingRoot(sessionId), file.path);
    uint64_t size = 0;
    if (!fileSize(stagedPath, size))
      return fail("file_missing", "staged map file is missing: " + file.path);
    if (size != file.bytes)
      return fail("file_size", "staged map file size mismatch: " + file.path);
    if (!stagedFileVerified(sessionId, file)) {
      // Compatibility path for a transfer staged by older firmware. New
      // uploads are hashed while streaming and only reach activation with a
      // verification receipt, so the normal activation path performs no
      // full-file reads.
      MapReadFile input(stagedPath);
      if (!input)
        return fail("file_sha256", "could not read staged map file: " +
                                       file.path);
      Sha256Hasher hasher;
      map_renderer_format::StreamValidator rendererValidator(file.path);
      std::array<uint8_t, 4096> buffer = {};
      while (input) {
        input.read(reinterpret_cast<char *>(buffer.data()), buffer.size());
        const size_t count = input.gcount();
        if (count <= 0)
          break;
        hasher.update(buffer.data(), static_cast<size_t>(count));
        if (!rendererValidator.feed(buffer.data(),
                                    static_cast<size_t>(count))) {
          return fail("file_renderer_format",
                      "staged map file is not renderer-compatible: " +
                          file.path);
        }
      }
      if (!input.eof() || !rendererValidator.finish())
        return fail("file_renderer_format",
                    "staged map file is not renderer-compatible: " +
                        file.path);
      std::string sha = hasher.finalHex();
      std::transform(sha.begin(), sha.end(), sha.begin(), ::tolower);
      std::string expected = file.sha256;
      std::transform(expected.begin(), expected.end(), expected.begin(),
                     ::tolower);
      if (sha != expected)
        return fail("file_sha256",
                    "staged map file sha256 mismatch: " + file.path);
      if (!markStagedFileVerified(sessionId, file))
        return fail("file_receipt",
                    "could not record staged map verification: " + file.path);
    }
    completed++;
    if (onProgress)
      onProgress({3, 5, completed, total});
  }
  const InstallStatus labels =
      validateLabelContracts(stagingRoot(sessionId), manifest, true);
  if (!labels.ok)
    return labels;
  return {true, "ok", ""};
}

InstallStatus MapTransferInstaller::prepareStagedArchive(
    const std::string &sessionId,
    const ActivationProgressCallback &onProgress) const {
  if (!safeId(sessionId))
    return fail("session_id", "session id contains unsafe characters");
  const std::string archivePath = stagedArchivePath(sessionId);
  if (!fileExists(archivePath))
    return {true, "legacy_files", ""};

  const std::string root = stagingRoot(sessionId);
  if (!mkdirs(root))
    return fail("archive_cleanup",
                "could not prepare archive staging directory");

  uint64_t archiveBytes = 0;
  if (!fileSize(archivePath, archiveBytes))
    return fail("archive_missing", "staged archive is missing");
  MapReadFile input(archivePath);
  if (!input)
    return fail("archive_open", "could not open staged archive");

  uint64_t manifestOffset = 0;
  uint64_t manifestBytes = 0;
  bool sawCentralDirectory = false;
  bool foundManifest = false;
  uint64_t offset = 0;
  int lastScanPercent = -1;
  const auto reportScanProgress = [&](uint64_t completed, bool force = false) {
    if (!onProgress)
      return;
    const int percent = archiveBytes == 0
                            ? 0
                            : static_cast<int>(std::min<uint64_t>(
                                  100, completed * 100 / archiveBytes));
    if (force || percent != lastScanPercent) {
      lastScanPercent = percent;
      onProgress({1, 5, completed, archiveBytes});
    }
  };
  reportScanProgress(0, true);
  while (offset + 4 <= archiveBytes) {
    uint8_t signatureBytes[4] = {};
    input.seek(static_cast<off_t>(offset));
    input.read(reinterpret_cast<char *>(signatureBytes),
               sizeof(signatureBytes));
    if (input.gcount() != static_cast<size_t>(sizeof(signatureBytes)))
      break;
    const uint32_t signature = readLe32(signatureBytes);
    if (signature == kZipCentralHeaderSignature ||
        signature == kZipEndSignature) {
      sawCentralDirectory = true;
      reportScanProgress(archiveBytes, true);
      break;
    }
    if (signature != kZipLocalHeaderSignature) {
      return fail("archive_header",
                  "stored archive has an invalid local header");
    }

    uint8_t header[26] = {};
    input.read(reinterpret_cast<char *>(header), sizeof(header));
    if (input.gcount() != static_cast<size_t>(sizeof(header))) {
      return fail("archive_truncated", "stored archive header is truncated");
    }
    const uint16_t flags = readLe16(header + 2);
    const uint16_t compression = readLe16(header + 4);
    const uint64_t compressedSize = readLe32(header + 14);
    const uint64_t uncompressedSize = readLe32(header + 18);
    const uint16_t nameLength = readLe16(header + 22);
    const uint16_t extraLength = readLe16(header + 24);
    if ((flags & 0x0009) != 0 || compression != 0 ||
        compressedSize != uncompressedSize || nameLength == 0 ||
        nameLength > 240) {
      return fail("archive_format",
                  "map archive must use stored entries without descriptors");
    }

    std::string path(nameLength, '\0');
    input.read(path.data(), static_cast<size_t>(nameLength));
    if (input.gcount() != static_cast<size_t>(nameLength) ||
        path.find('\0') != std::string::npos) {
      return fail("archive_path", "map archive contains an invalid path");
    }
    const uint64_t dataOffset = offset + 30 + nameLength + extraLength;
    if (dataOffset > archiveBytes ||
        compressedSize > archiveBytes - dataOffset) {
      return fail("archive_truncated",
                  "map archive entry extends past end of file");
    }

    const bool isManifest = path == "manifest.json";
    const bool isMapFile =
        startsWith(path, kVectMapPrefix) && safeRelativePath(path) &&
        (isMapBlockPath(path) ||
         map_renderer_format::isFontAssetPath(path));
    const bool isMetadata =
        path == "ATTRIBUTION.txt" || startsWith(path, "LICENSES/");
    if (!isManifest && !isMapFile && !isMetadata && path.back() != '/') {
      return fail("archive_path", "map archive contains an unexpected path");
    }

    if (isManifest) {
      if (foundManifest)
        return fail("archive_path", "map archive contains multiple manifests");
      if (compressedSize > kMaxManifestBytes)
        return fail("manifest_size", "manifest size is invalid");
      foundManifest = true;
      manifestOffset = dataOffset;
      manifestBytes = compressedSize;
    }
    offset = dataOffset + compressedSize;
    reportScanProgress(offset);
  }

  if (!sawCentralDirectory || !foundManifest)
    return fail("archive_truncated", "map archive is incomplete");

  const std::string manifestPath = joinPath(root, "manifest.json");
  const std::string manifestTemp = manifestPath + ".part";
  MapWriteFile manifestOutput(manifestTemp);
  if (!manifestOutput)
    return fail("archive_write", "could not create extracted manifest");
  input.clear();
  input.seek(static_cast<off_t>(manifestOffset));
  std::array<uint8_t, 4096> buffer = {};
  uint64_t remaining = manifestBytes;
  while (remaining > 0) {
    const size_t count =
        static_cast<size_t>(std::min<uint64_t>(remaining, buffer.size()));
    input.read(reinterpret_cast<char *>(buffer.data()),
               static_cast<size_t>(count));
    if (input.gcount() != static_cast<size_t>(count)) {
      manifestOutput.close();
      removeTree(manifestTemp);
      return fail("archive_truncated", "map archive data is truncated");
    }
    manifestOutput.write(reinterpret_cast<const char *>(buffer.data()),
                         static_cast<size_t>(count));
    if (!manifestOutput) {
      manifestOutput.close();
      removeTree(manifestTemp);
      return fail("archive_write", "could not write extracted manifest");
    }
    remaining -= count;
  }
  manifestOutput.close();
  if (!manifestOutput.good() || !removeTree(manifestPath) ||
      renameStoragePath(manifestTemp.c_str(), manifestPath.c_str()) != 0) {
    removeTree(manifestTemp);
    return fail("archive_write", "could not finish extracted manifest");
  }

  MapManifest manifest;
  InstallStatus parsed = readStagedManifest(sessionId, manifest);
  if (!parsed.ok)
    return parsed;
  uint64_t totalMapBytes = 0;
  for (const ManifestFile &file : manifest.files)
    totalMapBytes += file.bytes;

  uint64_t completedMapBytes = 0;
  int lastReportedPercent = -1;
  const auto reportProgress = [&](bool force = false) {
    if (!onProgress)
      return;
    const int percent =
        totalMapBytes == 0 ? (completedMapBytes > 0 ? 100 : 0)
                           : static_cast<int>(std::min<uint64_t>(
                                 100, completedMapBytes * 100 / totalMapBytes));
    if (force || percent != lastReportedPercent) {
      lastReportedPercent = percent;
      onProgress({2, 5, completedMapBytes, totalMapBytes});
    }
  };
  reportProgress(true);

  input.clear();
  offset = 0;
  size_t manifestFileIndex = 0;
  sawCentralDirectory = false;
  while (offset + 4 <= archiveBytes) {
    uint8_t signatureBytes[4] = {};
    input.seek(static_cast<off_t>(offset));
    input.read(reinterpret_cast<char *>(signatureBytes),
               sizeof(signatureBytes));
    if (input.gcount() != static_cast<size_t>(sizeof(signatureBytes)))
      break;
    const uint32_t signature = readLe32(signatureBytes);
    if (signature == kZipCentralHeaderSignature ||
        signature == kZipEndSignature) {
      sawCentralDirectory = true;
      break;
    }
    if (signature != kZipLocalHeaderSignature)
      return fail("archive_header",
                  "stored archive has an invalid local header");

    uint8_t header[26] = {};
    input.read(reinterpret_cast<char *>(header), sizeof(header));
    if (input.gcount() != static_cast<size_t>(sizeof(header)))
      return fail("archive_truncated", "stored archive header is truncated");
    const uint64_t compressedSize = readLe32(header + 14);
    const uint16_t nameLength = readLe16(header + 22);
    const uint16_t extraLength = readLe16(header + 24);
    std::string path(nameLength, '\0');
    input.read(path.data(), static_cast<size_t>(nameLength));
    if (input.gcount() != static_cast<size_t>(nameLength))
      return fail("archive_path", "map archive contains an invalid path");
    const uint64_t dataOffset = offset + 30 + nameLength + extraLength;
    const bool isMapFile = startsWith(path, kVectMapPrefix) &&
                           safeRelativePath(path) &&
                           (isMapBlockPath(path) ||
                            isFontAssetPath(path, manifest.mapId));
    if (isMapFile) {
      if (manifestFileIndex >= manifest.files.size() ||
          manifest.files[manifestFileIndex].path != path)
        return fail("archive_manifest",
                    "map archive files do not match the manifest");
      const ManifestFile &expected = manifest.files[manifestFileIndex++];
      if (compressedSize != expected.bytes)
        return fail("file_size", "archive map file size mismatch: " + path);

      if (stagedFileVerified(sessionId, expected)) {
        completedMapBytes += expected.bytes;
        reportProgress();
        offset = dataOffset + compressedSize;
        continue;
      }

      clearStagedFileVerification(sessionId, expected);
      const std::string destination = joinPath(root, path);
      const std::string tempDestination = destination + ".part";
      if (!mkdirs(dirnameOf(destination)))
        return fail("archive_mkdir",
                    "could not create extracted map directory");
      MapWriteFile output(tempDestination);
      if (!output)
        return fail("archive_write", "could not create extracted map file");
      input.seek(static_cast<off_t>(dataOffset));
      Sha256Hasher hasher;
      map_renderer_format::StreamValidator rendererValidator(path);
      remaining = compressedSize;
      while (remaining > 0) {
        const size_t count =
            static_cast<size_t>(std::min<uint64_t>(remaining, buffer.size()));
        input.read(reinterpret_cast<char *>(buffer.data()),
                   static_cast<size_t>(count));
        if (input.gcount() != static_cast<size_t>(count)) {
          output.close();
          removeTree(tempDestination);
          return fail("archive_truncated", "map archive data is truncated");
        }
        hasher.update(buffer.data(), count);
        if (!rendererValidator.feed(buffer.data(), count)) {
          output.close();
          removeTree(tempDestination);
          return fail("file_renderer_format",
                      "archive map file is not renderer-compatible: " +
                          path);
        }
        output.write(reinterpret_cast<const char *>(buffer.data()),
                     static_cast<size_t>(count));
        if (!output) {
          output.close();
          removeTree(tempDestination);
          return fail("archive_write", "could not write extracted map file");
        }
        remaining -= count;
        completedMapBytes += count;
        reportProgress();
      }
      output.close();
      if (!output.good()) {
        removeTree(tempDestination);
        return fail("archive_write", "could not finish extracted map file");
      }
      if (!rendererValidator.finish()) {
        removeTree(tempDestination);
        return fail("file_renderer_format",
                    "archive map file is not renderer-compatible: " + path);
      }
      std::string actualSha = hasher.finalHex();
      std::string expectedSha = expected.sha256;
      std::transform(expectedSha.begin(), expectedSha.end(),
                     expectedSha.begin(), ::tolower);
      if (actualSha != expectedSha) {
        removeTree(tempDestination);
        return fail("file_sha256", "archive map file sha256 mismatch: " + path);
      }
      if (!removeTree(destination) ||
          renameStoragePath(tempDestination.c_str(), destination.c_str()) != 0) {
        removeTree(tempDestination);
        return fail("archive_write", "could not publish extracted map file");
      }
      if (!markStagedFileVerified(sessionId, expected))
        return fail("file_receipt",
                    "could not record extracted map verification: " + path);
    }
    offset = dataOffset + compressedSize;
  }

  if (!sawCentralDirectory || manifestFileIndex != manifest.files.size())
    return fail("archive_manifest", "map archive is missing manifest files");
  completedMapBytes = totalMapBytes;
  reportProgress(true);
  return {true, "archive_extracted", ""};
}

InstallStatus
MapTransferInstaller::expectedStagedFile(const std::string &sessionId,
                                         const std::string &path,
                                         ManifestFile &file) const {
  if (!safeId(sessionId) || !safeRelativePath(path))
    return fail("path", "staged map path is invalid");
  MapManifest manifest;
  InstallStatus parsed = readStagedManifest(sessionId, manifest);
  if (!parsed.ok)
    return parsed;
  for (const ManifestFile &candidate : manifest.files) {
    if (candidate.path == path) {
      file = candidate;
      return {true, "ok", ""};
    }
  }
  return fail("manifest_path", "file is not declared by the staged manifest");
}

bool MapTransferInstaller::stagedFileVerified(const std::string &sessionId,
                                              const ManifestFile &file) const {
  uint64_t size = 0;
  if (!fileSize(joinPath(stagingRoot(sessionId), file.path), size) ||
      size != file.bytes) {
    return false;
  }
  std::string receipt;
  if (!readTextFile(verificationPath(sessionId, file), receipt, 96))
    return false;
  std::transform(receipt.begin(), receipt.end(), receipt.begin(), ::tolower);
  std::string expected = file.sha256;
  std::transform(expected.begin(), expected.end(), expected.begin(), ::tolower);
  return receipt == std::string(kRendererValidationReceiptPrefix) + expected;
}

bool MapTransferInstaller::markStagedFileVerified(
    const std::string &sessionId, const ManifestFile &file) const {
  if (!safeId(sessionId) || !safeRelativePath(file.path) ||
      !isHexSha256(file.sha256)) {
    return false;
  }
  std::string sha = file.sha256;
  std::transform(sha.begin(), sha.end(), sha.begin(), ::tolower);
  return writeTextFileAtomic(verificationPath(sessionId, file),
                             std::string(kRendererValidationReceiptPrefix) +
                                 sha);
}

void MapTransferInstaller::clearStagedFileVerification(
    const std::string &sessionId, const ManifestFile &file) const {
  removeTree(verificationPath(sessionId, file));
  removeTree(verificationPath(sessionId, file) + ".bak");
  removeTree(verificationPath(sessionId, file) + ".tmp");
}

InstallStatus MapTransferInstaller::activateStagedMap(
    const std::string &sessionId, const MapManifest &manifest,
    const ActivationProgressCallback &onProgress) const {
  if (!safeId(sessionId))
    return fail("session_id", "session id contains unsafe characters");
  if (!safeMapId(manifest.mapId))
    return fail("manifest_map_id", "mapId contains unsafe characters");

  const std::string transactionPath =
      joinPath(storageRoot_, kActivationTransactionFile);
  const std::string baseRoot = std::string("/VECTMAP/.maps/") + sessionId;
  std::string root = baseRoot;

  ActiveMapSelection previous;
  InstallStatus previousStatus = readActiveMap(previous);
  if (!previousStatus.ok && previousStatus.code != "active_missing")
    return previousStatus;
  if (previousStatus.ok && previous.sessionId == sessionId) {
    const bool stagedReplacement =
        fileExists(joinPath(stagingRoot(sessionId), "manifest.json"));
    if (!stagedReplacement &&
        installedMapReceiptMatches(previous.root, manifest)) {
      removeTree(stagingRoot(sessionId));
      return {true, "ok", ""};
    }
    const std::string repairDigest = sha256Hex(
        reinterpret_cast<const uint8_t *>(sessionId.data()), sessionId.size());
    const std::string repairName =
        sessionId.substr(0, 63) + "-repair-" + repairDigest.substr(0, 8);
    const std::string repairRoot = std::string("/VECTMAP/.maps/") + repairName;
    root = previous.root == repairRoot ? baseRoot : repairRoot;
  }
  const std::string destinationRoot = joinPath(storageRoot_, root);
  const MapTargetMetadata selectedTarget = targetMetadata(manifest);

  const auto transactionJson = [&](const char *phase) {
    return std::string("{\"sessionId\":\"") + sessionId + "\",\"mapId\":\"" +
           manifest.mapId + "\",\"root\":\"" + root + "\"" +
           targetMetadataJson(selectedTarget, "") +
           ",\"previousMapId\":\"" + jsonEscape(previous.mapId) +
           "\",\"previousSessionId\":\"" + jsonEscape(previous.sessionId) +
           "\",\"previousRoot\":\"" + jsonEscape(previous.root) + "\"" +
           targetMetadataJson(previous.target, "previous") +
           ",\"previousManifestReceipt\":\"" +
           jsonEscape(previous.manifestReceipt) +
           "\",\"previousSignedManifestReceipt\":\"" +
           jsonEscape(previous.signedManifestReceipt) + "\",\"phase\":\"" +
           phase + "\"}\n";
  };
  const auto abandonNewRoot = [&]() {
    const bool cleaned = removeTree(destinationRoot) &&
                         removeTree(stagingRoot(sessionId)) &&
                         removeTree(transactionPath + ".bak") &&
                         removeTree(transactionPath + ".tmp");
    return cleaned && removeTree(transactionPath);
  };

  if (!removeTree(destinationRoot))
    return fail("install_cleanup", "could not clear incomplete map version");
  if (onProgress)
    onProgress({4, 5, 0, manifest.files.size()});
  if (!writeTextFileAtomic(transactionPath, transactionJson(root_state::journalPhaseName(root_state::JournalPhase::Publishing)))) {
    return fail("transaction", "could not start map activation transaction");
  }
  if (!publishStagedFiles(sessionId, manifest, destinationRoot, onProgress)) {
    abandonNewRoot();
    return fail("publish_move", "could not publish verified map files");
  }
  if (!publishInstalledMetadata(sessionId, manifest, destinationRoot)) {
    abandonNewRoot();
    return fail("publish_metadata",
                "could not publish map verification metadata");
  }
  const InstallStatus labelStatus =
      validateLabelContracts(destinationRoot, manifest, false);
  if (!labelStatus.ok) {
    abandonNewRoot();
    return labelStatus;
  }
  if (!writeTextFileAtomic(transactionPath, transactionJson(root_state::journalPhaseName(root_state::JournalPhase::Ready)))) {
    abandonNewRoot();
    return fail("transaction", "could not prepare map activation switch");
  }

  if (onProgress)
    onProgress({5, 5, 0, 1});

  ActiveMapSelection selected;
  selected.mapId = manifest.mapId;
  selected.sessionId = sessionId;
  selected.root = root;
  selected.target = selectedTarget;
  if (previousStatus.ok) {
    selected.previousMapId = previous.mapId;
    selected.previousSessionId = previous.sessionId;
    selected.previousRoot = previous.root;
    selected.previousTarget = previous.target;
    selected.previousManifestReceipt = previous.manifestReceipt;
    selected.previousSignedManifestReceipt = previous.signedManifestReceipt;
  }
  if (!writeActiveMap(selected)) {
    InstallStatus recovered = recoverInterruptedActivation();
    if (!recovered.ok)
      return fail("active_recovery", recovered.message);
    return fail("active_write", "could not select installed map version");
  }
  if (onProgress)
    onProgress({5, 5, 1, 1});
  if (!writeTextFileAtomic(transactionPath, transactionJson(root_state::journalPhaseName(root_state::JournalPhase::Committed)))) {
    return {true, "cleanup_pending",
            "map selected; activation journal cleanup will retry"};
  }

  const bool cleanupComplete = removeTree(stagingRoot(sessionId)) &&
                               removeTree(transactionPath + ".bak") &&
                               removeTree(transactionPath + ".tmp");
  if (cleanupComplete && removeTree(transactionPath))
    return {true, "ok", ""};
  return {true, "cleanup_pending",
          "map installed; cleanup will retry after restart"};
}

InstallStatus
MapTransferInstaller::readReadyStreamMap(const std::string &sessionId,
                                         ReadyStreamMap &ready) const {
  return readStreamMapMetadata(sessionId, ready, false);
}

InstallStatus MapTransferInstaller::readPreparedOperation(
    const std::string &sessionId, ReadyStreamMap &prepared) const {
  return readStreamMapMetadata(sessionId, prepared, true);
}

InstallStatus MapTransferInstaller::readStreamMapMetadata(
    const std::string &sessionId, ReadyStreamMap &ready, bool prepared,
    std::string *validatedMarker, const std::string *observedDigest) const {
  ready = ReadyStreamMap();
  if (validatedMarker) validatedMarker->clear();
  if (!safeId(sessionId))
    return fail("stream_session_id", "stream session ID is invalid");
  ready.sessionId = sessionId;
  ready.root = std::string("/VECTMAP/.maps/") + sessionId;
  const std::string root = joinPath(storageRoot_, ready.root);
  const auto candidates = [](const std::string &path) {
    return std::array<std::string, 2>{path, path + ".bak"};
  };
  const auto parseMarker = [&](const std::string &marker,
                               ReadyStreamMap &candidate) {
    candidate = ReadyStreamMap();
    candidate.sessionId = sessionId;
    candidate.root = std::string("/VECTMAP/.maps/") + sessionId;
    candidate.mapId = jsonStringValue(marker, "mapId");
    candidate.operationID = jsonStringValue(marker, "operationID");
    candidate.manifestReceipt = jsonStringValue(marker, "manifestReceipt");
    candidate.signedManifestReceipt =
        jsonStringValue(marker, "signedManifestReceipt");
    const uint64_t protocolVersion = jsonUintValue(marker, "protocolVersion");
    const uint64_t formatVersion = jsonUintValue(marker, "streamFormatVersion");
    const uint64_t validationVersion =
        jsonUintValue(marker, "validationVersion");
    const uint64_t fileCount = jsonUintValue(marker, "fileCount");
    candidate.payloadBytes = jsonUintValue(marker, "payloadBytes");
    if (jsonStringValue(marker, "sessionId") != sessionId ||
        protocolVersion != 2 || formatVersion != 1 || validationVersion != 1 ||
        !safeMapId(candidate.mapId) ||
        !isHexSha256(candidate.manifestReceipt) ||
        !isHexSha256(candidate.signedManifestReceipt) || fileCount == 0 ||
        fileCount > 100000 || candidate.payloadBytes == 0 ||
        candidate.payloadBytes > 512ULL * 1024ULL * 1024ULL) {
      return false;
    }
    candidate.fileCount = static_cast<uint32_t>(fileCount);
    return true;
  };
  std::string value, selectedMarker;
  bool markerFound = false;
  bool markerIoError = false;
  bool operationReady = prepared;
  if (!operationReady) {
    const auto opReadyProbe = probeMarker(root, root_state::Marker::OperationReady);
    if (opReadyProbe == MarkerProbe::IoError)
      return fail("stream_ready_read",
                  "stream map ready marker could not be read");
    operationReady = opReadyProbe == MarkerProbe::Present;
  }
  for (const std::string &path : candidates(root_state::markerPath(root,
           prepared ? root_state::Marker::OperationPrepared
                    : (operationReady ? root_state::Marker::OperationReady
                                      : root_state::Marker::Ready)))) {
    ReadyStreamMap candidate;
    const auto read = readBoundedText(path, value, 2048);
    if (read == TextRead::Error) {
      markerIoError = true;
      continue;
    }
    if (read == TextRead::Complete && parseMarker(value, candidate) &&
        (!operationReady || (candidate.operationID.size() == 32 &&
          std::all_of(candidate.operationID.begin(), candidate.operationID.end(), [](char c) {
            return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f');
          })))) {
      ready = std::move(candidate);
      if (validatedMarker) selectedMarker = value;
      markerFound = true;
      break;
    }
  }
  if (!markerFound) {
    if (markerIoError)
      return fail("stream_ready_read",
                  "stream map ready marker could not be read");
    return fail("stream_ready_invalid",
                "stream map ready marker is missing or invalid");
  }

  // The writer publishes `.ready` only after every file was hashed, fsynced,
  // renamed, and covered by the completion checkpoint. This metadata probe
  // alone cannot authorize selection. Recheck current bytes before the
  // pointer switch, including during transaction replay.
  // Inventory already read and hashed the exact input it will parse. Never
  // authorize one copy using a digest obtained from the other copy.
  bool manifestFound = observedDigest && *observedDigest == ready.manifestReceipt;
  if (!observedDigest) {
    bool manifestIoError = false;
    for (const std::string &path :
         candidates(joinPath(root, kInstalledManifestFile))) {
      struct stat st{};
      const auto probe = probePath(path, false, &st);
      if (probe == PathProbe::IoError) {
        manifestIoError = true;
        continue;
      }
      if (probe != PathProbe::Present || st.st_size <= 0 ||
          static_cast<uint64_t>(st.st_size) > kMaxManifestBytes)
        continue;
      std::string receipt;
      const auto hashed = hashFileSha256(path, receipt, HashSource::Metadata);
      if (hashed == FileHash::IoError) {
        manifestIoError = true;
        continue;
      }
      if (hashed == FileHash::Ok && receipt == ready.manifestReceipt) {
        manifestFound = true;
        break;
      }
    }
    if (!manifestFound && manifestIoError) {
      return fail("stream_ready_read",
                  "stream map manifest could not be read");
    }
  }
  if (!manifestFound) {
    return fail("stream_manifest_receipt",
                "stream map manifest or receipt does not match");
  }
  bool receiptFound = false;
  bool receiptIoError = false;
  for (const std::string &path :
       candidates(joinPath(root, kInstalledReceiptFile))) {
    const auto read = readBoundedText(path, value, 64);
    if (read == TextRead::Error) {
      receiptIoError = true;
      continue;
    }
    if (read == TextRead::Complete && value == ready.manifestReceipt) {
      receiptFound = true;
      break;
    }
  }
  if (!receiptFound) {
    if (receiptIoError) {
      return fail("stream_ready_read",
                  "stream installed receipt could not be read");
    }
    return fail("stream_installed_receipt",
                "stream installed receipt does not match");
  }
  const std::string checkpointPath = joinPath(root, kStreamCheckpointFile);
  const auto cpPrimary = probePath(checkpointPath, false);
  const auto cpBackup = probePath(checkpointPath + ".bak", false);
  if (cpPrimary == PathProbe::IoError || cpBackup == PathProbe::IoError) {
    return fail("stream_ready_read",
                "stream completion checkpoint could not be read");
  }
  if (cpPrimary == PathProbe::Present || cpBackup == PathProbe::Present) {
    bool checkpointFound = false;
    bool checkpointIoError = false;
    for (const std::string &path : candidates(checkpointPath)) {
      const auto read = readBoundedText(path, value, 4096);
      if (read == TextRead::Error) {
        checkpointIoError = true;
        continue;
      }
      if (read == TextRead::Complete &&
          jsonStringValue(value, "sessionId") == ready.sessionId &&
          jsonStringValue(value, "mapId") == ready.mapId &&
          jsonStringValue(value, "manifestReceipt") == ready.manifestReceipt &&
          jsonStringValue(value, "signedManifestReceipt") ==
              ready.signedManifestReceipt &&
          jsonUintValue(value, "completedFilePrefix") == ready.fileCount &&
          jsonUintValue(value, "completedPayloadBytes") == ready.payloadBytes &&
          jsonUintValue(value, "totalFiles") == ready.fileCount &&
          jsonUintValue(value, "totalPayloadBytes") == ready.payloadBytes) {
        checkpointFound = true;
        break;
      }
    }
    if (!checkpointFound) {
      if (checkpointIoError) {
        return fail("stream_ready_read",
                    "stream completion checkpoint could not be read");
      }
      return fail("stream_checkpoint_invalid",
                  "stream completion checkpoint is invalid");
    }
  }
  if (validatedMarker) *validatedMarker = std::move(selectedMarker);
  return {true, "stream_ready", ""};
}

InstallStatus MapTransferInstaller::promotePreparedOperation(
    const std::string &sessionId, const std::string &operationID) const {
  ReadyStreamMap metadata;
  std::string marker;
  auto status = readStreamMapMetadata(sessionId, metadata, true, &marker);
  if (!status.ok) {
    // A prior promotion may have completed before its response was lost.
    status = readStreamMapMetadata(sessionId, metadata, false, &marker);
    if (!status.ok) return status;
  }
  if (metadata.operationID != operationID || operationID.empty() ||
      !acceptedMapOperation(storageRoot_, operationDeviceID_, operationID,
                            sessionId, metadata.manifestReceipt, metadata.signedManifestReceipt))
    return fail("operation_not_accepted", "prepared map has no matching accepted commit");
  const std::string root = joinPath(storageRoot_, metadata.root);
  // Publish the exact envelope that passed semantic and receipt validation.
  // A readable but torn primary must not replace its verified backup here.
  if (!writeTextFileAtomic(joinPath(root, ".operation-ready"), marker))
    return fail("operation_ready_write", "accepted map ready marker needs recovery");
  const std::string pending =
      "{\"manifestReceipt\":\"" + metadata.manifestReceipt + "\",\"mapId\":\"" +
      jsonEscape(metadata.mapId) + "\",\"root\":\"" + metadata.root +
      "\",\"sessionId\":\"" + jsonEscape(sessionId) + "\",\"signedManifestReceipt\":\"" +
      metadata.signedManifestReceipt + "\"}\n";
  if (!writeTextFileAtomic(joinPath(storageRoot_, kPendingStreamActivationFile), pending))
    return fail("operation_pending_write", "accepted map activation intent needs recovery");
  // Identical signed bytes may re-promote a completed library version. Keep
  // that completion evidence before the consumed state is reset, so a failed
  // reactivation restores the version instead of discarding it as staging.
  for (const auto &suffix : {"", ".bak"}) {
    std::string consumed;
    // A live check, not a view: this loop writes the marker it checks.
    if (rootMarkerPresent(root, root_state::Marker::LibraryRetained) ||
        !readTextFile(joinPath(root, kStreamConsumedFile) + suffix, consumed, 2048) ||
        jsonStringValue(consumed, "sessionId") != sessionId ||
        jsonStringValue(consumed, "mapId") != metadata.mapId ||
        jsonStringValue(consumed, "manifestReceipt") != metadata.manifestReceipt ||
        jsonStringValue(consumed, "signedManifestReceipt") != metadata.signedManifestReceipt)
      continue;
    if (!writeTextFileAtomic(joinPath(root, kLibraryRetainedFile), consumed))
      return fail("operation_library_retain", "completed library version evidence must retry");
  }
  if (!removeTree(joinPath(root,kStreamConsumedFile)) ||
      !removeTree(joinPath(root,kStreamConsumedFile)+".bak") ||
      !removeTree(joinPath(root,kStreamConsumedFile)+".tmp"))
    return fail("operation_consumed_reset","accepted operation consumed-state reset must retry");
  return {true, "operation_accepted", ""};
}

InstallStatus MapTransferInstaller::cancelOperationStaging(
    const std::string &sessionId, const std::string &operationID) const {
  if (!safeId(sessionId)) return fail("operation_identity","invalid cancellation identity");
  MapOperationStorage storage(storageRoot_); operation::Store store(storage,operationDeviceID_);
  if (store.restore()!=operation::Result::Ok) return fail("operation_storage","cancellation ledger unavailable");
  bool cancelled=false;
  for (const auto &record : store.records()) {
    if (record.identity.operation==operationID && record.identity.session==sessionId &&
        record.phase==operation::Phase::Cancelled) cancelled=true;
    if (record.identity.operation!=operationID && record.identity.session==sessionId &&
        (record.phase==operation::Phase::Receiving || record.phase==operation::Phase::Prepared || record.phase==operation::Phase::Accepted))
      return fail("operation_cleanup_conflict","another attempt uses the same content root");
  }
  if (!cancelled) return fail("operation_not_cancelled","cancellation must persist before staging cleanup");
  ReadyStreamMap prepared;
  const auto root=joinPath(storageRoot_,std::string("/VECTMAP/.maps/")+sessionId);
  auto rootState=rootMarkers(root);
  const bool marker=rootState.has(root_state::Marker::OperationPrepared);
  if (marker && (!readPreparedOperation(sessionId,prepared).ok || prepared.operationID!=operationID))
    return fail("operation_cleanup_conflict","prepared metadata belongs to another attempt");
  ActiveMapSelection active; const auto selected=readActiveMap(active);
  const auto relative=std::string("/VECTMAP/.maps/")+sessionId;
  const bool completedLibraryMap = rootState.has(root_state::Marker::Consumed);
  if (completedLibraryMap || (selected.ok && (active.root==relative || active.previousRoot==relative))) {
    // Preparing/retransmitting identical bytes does not own the pre-existing
    // selected or rollback map. Cancel only this attempt's separate envelope.
    if (!marker || (removeTree(joinPath(root,".operation-prepared")) &&
                    removeTree(joinPath(root,".operation-prepared.bak")) &&
                    removeTree(joinPath(root,".operation-prepared.tmp"))))
      return {true,"operation_cancelled_staging",""};
    return fail("operation_cleanup","cancelled envelope cleanup must retry");
  }
  if (!selected.ok && selected.code!="active_missing") return selected;
  return discardUnselectedStreamMap(sessionId);
}

InstallStatus MapTransferInstaller::finalizeOperation(
    const std::string &sessionId, const std::string &operationID) const {
  if (!safeId(sessionId) || operationID.empty()) return fail("operation_identity","invalid terminal operation");
  struct Workspace : ActivationOperationWorkspace {
    ReadyStreamMap ready;
    ActiveMapSelection selected;
    std::array<std::string,3> damagedPaths, damagedBytes;
    using ActivationOperationWorkspace::ActivationOperationWorkspace;
  };
  const auto workspace = makeActivationWorkspace<Workspace>(storageRoot_, operationDeviceID_);
  auto &store = workspace->store;
  if (store.restore()!=operation::Result::Ok) return fail("operation_storage","terminal ledger unavailable");
  const operation::Record *record=nullptr;
  for (const auto &candidate : store.records())
    if (candidate.identity.operation==operationID && candidate.identity.session==sessionId) record=&candidate;
  if (!record || (record->phase!=operation::Phase::Installed && record->phase!=operation::Phase::Failed))
    return fail("operation_not_terminal","renderer result is not persisted");
  auto &ready = workspace->ready;
  auto &selected = workspace->selected;
  if (record->phase==operation::Phase::Installed &&
      (!readReadyStreamMap(sessionId,ready).ok || ready.operationID!=operationID ||
       ready.mapId!=record->identity.map || ready.manifestReceipt!=record->identity.manifest ||
       ready.signedManifestReceipt!=record->identity.signedManifest ||
       !readActiveMap(selected).ok || selected.root!=ready.root || selected.sessionId!=sessionId ||
       selected.mapId!=ready.mapId || selected.manifestReceipt!=ready.manifestReceipt ||
       selected.signedManifestReceipt!=ready.signedManifestReceipt))
    return fail("operation_cleanup_selection","terminal selection does not match persisted receipt");
  const auto transactionPath=joinPath(storageRoot_,kActivationTransactionFile);
  size_t damaged=0;
  for (const auto &path : {transactionPath,transactionPath+".bak",transactionPath+".tmp"}) {
    std::string transaction;
    if (!fileExists(path)) continue;
    if (!readTextFile(path,transaction,kActivationTransactionBytes))
      return fail("operation_cleanup_conflict","activation journal is unreadable");
    const auto owner=jsonStringValue(transaction,"operationID");
    const auto session=jsonStringValue(transaction,"sessionId");
    const auto protocol=jsonUintValue(transaction,"protocolVersion");
    const auto contradicts=[&](const char *key,const std::string &expected) {
      const auto value=jsonStringValue(transaction,key);
      return !value.empty() && value!=expected;
    };
    if ((!owner.empty() && owner!=operationID) || (!session.empty() && session!=sessionId) ||
        (protocol!=0 && protocol!=2) || contradicts("mapId",record->identity.map) ||
        contradicts("manifestReceipt",record->identity.manifest) ||
        contradicts("signedManifestReceipt",record->identity.signedManifest) ||
        contradicts("root",std::string("/VECTMAP/.maps/")+sessionId))
      return fail("operation_cleanup_conflict","another transaction owns recovery evidence");
    if (owner==operationID && session==sessionId && protocol==2 &&
        transaction.find('\0')==std::string::npos) continue;
    workspace->damagedPaths[damaged]=path;
    workspace->damagedBytes[damaged++]=std::move(transaction);
  }
  // Inventory primary, backup and temporary before mutating any. Never infer
  // Installed from a pointer, a damaged journal or a scan of ready roots.
  if (damaged!=0) {
    // Retirement rests on this operation's own verified payload. A legacy
    // archive predecessor has no signed receipt and is not touched here.
    selected.previousRoot.clear();
    if (record->phase!=operation::Phase::Installed ||
        std::any_of(store.records().begin(),store.records().end(),[&](const operation::Record &other) {
          return other.phase==operation::Phase::Accepted && other.identity.operation!=operationID;
        }) || !anchorSelectionVerified(selected))
      return fail("operation_cleanup_conflict","corrupt activation journal requires verified recovery");
    for (size_t index=0;index<damaged;++index)
      if (!quarantineTransaction(workspace->damagedPaths[index],workspace->damagedBytes[index],operationID))
        return fail("operation_cleanup_conflict","activation evidence quarantine must retry");
  }
  if (record->phase==operation::Phase::Installed) {
    const auto root=joinPath(storageRoot_,ready.root);
    if (!markStreamActivationConsumed(ready) || !clearPendingStreamActivation(sessionId) ||
        !removeTree(joinPath(root,kStreamCheckpointFile)) || !removeTree(joinPath(root,kStreamInstallingFile)) ||
        !removeTree(joinPath(root,".operation-prepared")) || !removeTree(joinPath(root,".operation-prepared.bak")) ||
        !removeTree(joinPath(root,kLibraryRetainedFile)))
      return fail("operation_cleanup","confirmed operation cleanup must retry");
  } else {
    std::string transaction;
    auto &selected = workspace->selected;
    const bool retained=readTextFile(transactionPath,transaction,kActivationTransactionBytes) &&
        jsonUintValue(transaction,"retainedSelection")==1 && readActiveMap(selected).ok &&
        selected.sessionId==sessionId && selected.manifestReceipt==record->identity.manifest &&
        selected.signedManifestReceipt==record->identity.signedManifest;
    if (retained) {
      const auto root=joinPath(storageRoot_,selected.root);
      auto &ready = workspace->ready;
      if (!readReadyStreamMap(sessionId,ready).ok || ready.operationID!=operationID ||
          !markStreamActivationConsumed(ready))
        return fail("operation_cleanup","failed retained selection disposition must retry");
      if (!clearPendingStreamActivation(sessionId) || !removeTree(joinPath(root,".operation-prepared")) ||
          !removeTree(joinPath(root,".operation-prepared.bak")) ||
          !removeTree(joinPath(root,kLibraryRetainedFile)))
        return fail("operation_cleanup","retained map cleanup must retry");
    } else {
      const auto discarded=discardUnselectedStreamMap(sessionId);
      if (!discarded.ok) return discarded;
    }
  }
  if (!removeTree(transactionPath+".tmp") || !removeTree(transactionPath+".bak") || !removeTree(transactionPath))
    return fail("operation_cleanup","terminal journal cleanup must retry");
  return {true,"operation_terminal_cleaned",""};
}

bool MapTransferInstaller::quarantineTransaction(const std::string &path,
    const std::string &bytes, const std::string &operationID) const {
  const auto destination=path+".corrupt-"+operationID;
  std::string preserved;
  if (fileExists(destination)) {
    // A previous interrupted recovery may already own this bounded slot.
    return readTextFile(destination,preserved,kActivationTransactionBytes) && preserved==bytes;
  }
  if (fileExists(destination+".bak") &&
      (!readTextFile(destination+".bak",preserved,kActivationTransactionBytes) || preserved!=bytes)) return false;
  const auto directory=joinPath(storageRoot_,"/VECTMAP");
  std::unique_ptr<DIR,DirectoryCloser> entries(::opendir(directory.c_str()));
  if (!entries) return false;
  size_t count=0;
  while (const auto *entry=::readdir(entries.get())) {
    const std::string name=entry->d_name;
    if (name==destination.substr(directory.size()+1)+".tmp" ||
        name==destination.substr(directory.size()+1)+".bak") continue;
    if (startsWith(name,".activation-transaction.json") && name.find(".corrupt-")!=std::string::npos)
      ++count;
  }
  entries.reset();
  // Preserve at most four 4-KiB journals; exhaustion requires explicit archive,
  // never silent deletion or replacement of earlier failure evidence.
  // Copy, sync and verify before retiring the original. A failed readback or
  // interruption must leave a discoverable obligation at its original path.
  if (count>=4 || !writeTextFileAtomic(destination,bytes)) return false;
  return readTextFile(destination,preserved,kActivationTransactionBytes) && preserved==bytes;
}

InstallStatus MapTransferInstaller::recoverTerminalSelection() const {
  struct Workspace { ActiveMapSelection selected; ReadyStreamMap ready; };
  const auto workspace=makeActivationWorkspace<Workspace>();
  auto &selected=workspace->selected;
  auto &ready=workspace->ready;
  const bool ledgerPresent=fileExists(joinPath(storageRoot_,"/VECTMAP/.operations-v1-0")) ||
      fileExists(joinPath(storageRoot_,"/VECTMAP/.operations-v1-1"));
  if (!readActiveMap(selected).ok && !ledgerPresent) {
    // Availability-only recovery of an exact verified predecessor. This never
    // creates an operation receipt or authorizes clearing durable evidence.
    const auto anchor=recoverSelectionAnchor();
    if (!anchor.ok || !readActiveMap(selected).ok)
      return fail("operation_recovery_unresolved","no verified recovery selection");
  }
  if (!readReadyStreamMap(selected.sessionId,ready).ok)
    return fail("operation_recovery_unresolved","ready identity requires reconciliation");
  if (ready.operationID.empty())
    return ledgerPresent ? fail("operation_recovery_unresolved","durable operation evidence requires reconciliation")
                         : InstallStatus{true,"operation_recovery_none",""};
  // finalizeOperation restores and validates the device ledger, including
  // acknowledged tombstones. Accepted/foreign/missing results stay unresolved.
  return finalizeOperation(selected.sessionId,ready.operationID);
}

bool MapTransferInstaller::clearPendingStreamActivation(
    const std::string &sessionId) const {
  const std::string path = joinPath(storageRoot_, kPendingStreamActivationFile);
  if (!fileExists(path) && !fileExists(path + ".bak"))
    return removeTree(path + ".tmp") && removeTree(path + ".bak");
  std::string pending;
  if ((!readTextFile(path, pending, 2048) &&
       !readTextFile(path + ".bak", pending, 2048)) ||
      jsonStringValue(pending, "sessionId") != sessionId) {
    return false;
  }
  return removeTree(path) && removeTree(path + ".tmp") &&
         removeTree(path + ".bak");
}

bool MapTransferInstaller::markStreamActivationConsumed(
    const ReadyStreamMap &ready) const {
  const std::string marker =
      std::string("{\"manifestReceipt\":\"") + ready.manifestReceipt +
      "\",\"mapId\":\"" + jsonEscape(ready.mapId) + "\",\"sessionId\":\"" +
      jsonEscape(ready.sessionId) + "\",\"signedManifestReceipt\":\"" +
      ready.signedManifestReceipt + "\",\"operationID\":\"" + ready.operationID + "\"}\n";
  return writeTextFileAtomic(
      joinPath(joinPath(storageRoot_, ready.root), kStreamConsumedFile),
      marker);
}

bool MapTransferInstaller::restoreRetainedLibraryVersion(
    const std::string &sessionId) const {
  if (!safeId(sessionId)) return false;
  const auto root = joinPath(storageRoot_, std::string("/VECTMAP/.maps/") + sessionId);
  std::string retained;
  ReadyStreamMap ready;
  if (!readTextFile(joinPath(root, kLibraryRetainedFile), retained, 2048) ||
      !readReadyStreamMap(sessionId, ready).ok ||
      jsonStringValue(retained, "sessionId") != sessionId ||
      jsonStringValue(retained, "mapId") != ready.mapId ||
      jsonStringValue(retained, "manifestReceipt") != ready.manifestReceipt ||
      jsonStringValue(retained, "signedManifestReceipt") != ready.signedManifestReceipt)
    return false;
  // The identical verified bytes regain completed authority under the current
  // ready marker; the failed attempt itself never becomes an Installed receipt.
  return markStreamActivationConsumed(ready) &&
         removeTree(joinPath(root, ".operation-prepared")) &&
         removeTree(joinPath(root, ".operation-prepared.bak")) &&
         removeTree(joinPath(root, kLibraryRetainedFile));
}

bool MapTransferInstaller::preparationBlocksActivation(const ReadyStreamMap &ready) const {
  const auto root=joinPath(storageRoot_,ready.root);
  if (!rootMarkerPresent(root, root_state::Marker::OperationPrepared)) return false;
  ReadyStreamMap prepared;
  // A new preparation must not inherit an older legacy or consumed operation's
  // ready authority merely because signed content reuses the same root/session.
  return !readPreparedOperation(ready.sessionId,prepared).ok ||
      ready.operationID.empty() || prepared.operationID!=ready.operationID;
}

InstallStatus MapTransferInstaller::recoverStreamSelection() const {
  if (!hasInterruptedActivation()) {
    ActiveMapSelection canonical;
    if (!readActiveMap(canonical).ok) {
      const auto recovered = recoverActiveSelection();
      if (!recovered.ok) return recovered;
    }
  }
  if (hasInterruptedActivation()) {
    InstallStatus recovered = recoverInterruptedActivation();
    if (!recovered.ok)
      return recovered;
  }
  return {true, "ok", ""};
}

InstallStatus MapTransferInstaller::activateReadyStreamMap(
    const std::string &sessionId,
    const ActivationProgressCallback &onProgress,
    ActivationRecoveryCallback onRecovery, void *recoveryContext) const {
  const auto recovered = recoverStreamSelection();
  if (!recovered.ok) return recovered;
  bool needsSelectionRecovery = false;
  const auto selected = selectReadyStreamMap(sessionId, onProgress,
                                            needsSelectionRecovery);
  if (needsSelectionRecovery) {
    if (onRecovery) onRecovery(recoveryContext, selected.code.c_str());
    // A failed canonical write can require a full predecessor rehash. The
    // selection phase must return before recovery reserves its own frame.
    const auto recovery = recoverInterruptedActivation();
    if (!recovery.ok) return recovery;
  }
  return selected;
}

InstallStatus MapTransferInstaller::selectReadyStreamMap(
    const std::string &sessionId,
    const ActivationProgressCallback &onProgress,
    bool &needsSelectionRecovery) const {
  struct Workspace {
    ReadyStreamMap ready;
    MapManifest manifest;
    MapTargetMetadata target;
    ActiveMapSelection previous, selected;
  };
  const auto workspace = makeActivationWorkspace<Workspace>();
  auto &ready = workspace->ready;
  InstallStatus readyStatus = readReadyStreamMap(sessionId, ready);
  if (!readyStatus.ok)
    return readyStatus;
  if (preparationBlocksActivation(ready))
    return fail("operation_prepared_uncommitted","prepared map requires its own explicit commit");
  if (!ready.operationID.empty() &&
      !acceptedMapOperation(storageRoot_, operationDeviceID_, ready.operationID,
                            ready.sessionId, ready.manifestReceipt, ready.signedManifestReceipt))
    return fail("operation_not_accepted", "map operation authorization requires reconciliation");
  auto &readyManifest = workspace->manifest;
  const InstallStatus manifestStatus =
      readInstalledManifest(ready.root, readyManifest, &ready.manifestReceipt, &ready);
  if (!manifestStatus.ok)
    return manifestStatus;
  if (readyManifest.mapId!=ready.mapId)
    return fail("stream_manifest_identity","ready metadata map ID does not match signed content");
  // Split the first third of the final step between payload digests and
  // renderer contracts. A checkpoint describes bytes received in the past.
  // For label-aware maps, authenticate each FMB from the same bytes
  // consumed by the renderer validator. Legacy maps have no such pass.
  const auto blockDigest = readyManifest.formatVersion >= 2 &&
                                   readyManifest.formatVersion <= 5
                               ? BlockDigest::DuringValidation
                               : BlockDigest::Separate;
  if (checkStreamPayload(ready.root, readyManifest, onProgress, blockDigest) !=
      RootCheck::Ready)
    return fail("stream_payload_integrity", "installed map payload does not match manifest");
  const auto scanProgress = [&onProgress](const ActivationProgress &scan) {
    if (onProgress) onProgress({3, 3, scan.total + scan.completed, scan.total * 6});
  };
  const InstallStatus labelStatus = validateLabelContracts(
      joinPath(storageRoot_, ready.root), readyManifest, false, scanProgress, blockDigest);
  if (!labelStatus.ok)
    return labelStatus;
  // The payload was just read in full, which settles an earlier verdict on it.
  if (!clearContentsMarker(ready.root))
    return fail("stream_contents_marker", "could not settle the map contents record");
  workspace->target = targetMetadata(readyManifest);
  const auto &selectedTarget = workspace->target;
  auto &previous = workspace->previous;
  InstallStatus previousStatus = readActiveMap(previous);
  if (!previousStatus.ok && previousStatus.code != "active_missing")
    return previousStatus;
  if (previousStatus.ok && previous.root == ready.root) {
    if (previous.mapId != ready.mapId ||
        previous.signedManifestReceipt != ready.signedManifestReceipt) {
      return fail("stream_active_conflict",
                  "active stream root has a different identity");
    }
    if (!targetMetadataMatches(previous.target, selectedTarget)) {
      previous.target = selectedTarget;
      if (!writeActiveMap(previous))
        return fail("stream_active_write",
                    "could not refresh active map target metadata");
    }
    if (!ready.operationID.empty()) {
      const std::string transaction = streamActivationTransaction(
          ready, selectedTarget, previous, root_state::journalPhaseName(root_state::JournalPhase::Ready), true);
      if (!writeTextFileAtomic(joinPath(storageRoot_,kActivationTransactionFile),transaction))
        return fail("operation_transaction","could not retain renderer recovery evidence");
      return {true,"operation_selected_pending_renderer",""};
    }
    const bool cleaned = markStreamActivationConsumed(ready) &&
                         clearPendingStreamActivation(sessionId) &&
                         removeTree(joinPath(joinPath(storageRoot_, ready.root),
                                             kStreamCheckpointFile)) &&
                         removeTree(joinPath(joinPath(storageRoot_, ready.root),
                                             kStreamInstallingFile));
    if (onProgress)
      onProgress({3, 3, 3, 3});
    return cleaned ? InstallStatus{true, "stream_installed", ""}
                   : InstallStatus{true, "cleanup_pending",
                                   "map is active; cleanup will retry"};
  }
  std::string pending;
  const std::string pendingPath =
      joinPath(storageRoot_, kPendingStreamActivationFile);
  if ((!readTextFile(pendingPath, pending, 2048) &&
       !readTextFile(pendingPath + ".bak", pending, 2048)) ||
      jsonStringValue(pending, "sessionId") != ready.sessionId ||
      jsonStringValue(pending, "mapId") != ready.mapId ||
      jsonStringValue(pending, "root") != ready.root ||
      jsonStringValue(pending, "manifestReceipt") != ready.manifestReceipt ||
      jsonStringValue(pending, "signedManifestReceipt") !=
          ready.signedManifestReceipt) {
    return fail("stream_pending_invalid",
                "pending stream activation does not match ready map");
  }
  const std::string transactionPath =
      joinPath(storageRoot_, kActivationTransactionFile);
  const auto transaction = [&](const char *phase) {
    return streamActivationTransaction(ready, selectedTarget, previous, phase);
  };
  if (!writeTextFileAtomic(transactionPath, transaction(root_state::journalPhaseName(root_state::JournalPhase::Ready))))
    return fail("stream_transaction_write",
                "could not start stream activation transaction");
  if (onProgress)
    onProgress({3, 3, 1, 3});
  auto &selected = workspace->selected;
  selected.mapId = ready.mapId;
  selected.sessionId = ready.sessionId;
  selected.root = ready.root;
  selected.target = selectedTarget;
  selected.manifestReceipt = ready.manifestReceipt;
  selected.signedManifestReceipt = ready.signedManifestReceipt;
  if (previousStatus.ok) {
    selected.previousMapId = previous.mapId;
    selected.previousSessionId = previous.sessionId;
    selected.previousRoot = previous.root;
    selected.previousTarget = previous.target;
    selected.previousManifestReceipt = previous.manifestReceipt;
    selected.previousSignedManifestReceipt = previous.signedManifestReceipt;
  }
  if (!writeActiveMap(selected)) {
    needsSelectionRecovery = true;
    return fail("stream_active_write", "could not select ready map");
  }
  if (onProgress)
    onProgress({3, 3, 2, 3});
  if (!ready.operationID.empty())
    return {true,"operation_selected_pending_renderer",""};
  if (!markStreamActivationConsumed(ready))
    return {true, "cleanup_pending",
            "stream map selected; consumed marker will retry"};
  if (!writeTextFileAtomic(transactionPath, transaction(root_state::journalPhaseName(root_state::JournalPhase::Committed))))
    return {true, "cleanup_pending",
            "stream map selected; journal cleanup will retry"};
  const std::string root = joinPath(storageRoot_, ready.root);
  const bool cleaned = markStreamActivationConsumed(ready) &&
                       clearPendingStreamActivation(sessionId) &&
                       removeTree(joinPath(root, kStreamCheckpointFile)) &&
                       removeTree(joinPath(root, kStreamInstallingFile)) &&
                       removeTree(transactionPath + ".tmp") &&
                       removeTree(transactionPath + ".bak") &&
                       removeTree(transactionPath);
  if (onProgress)
    onProgress({3, 3, 3, 3});
  return cleaned ? InstallStatus{true, "stream_installed", ""}
                 : InstallStatus{true, "cleanup_pending",
                                 "stream map installed; cleanup will retry"};
}

InstallStatus MapTransferInstaller::recoverPendingStreamActivation(
    const ActivationProgressCallback &onProgress,
    ActivationRecoveryCallback onRecovery, void *recoveryContext) const {
  const auto recovered = recoverStreamSelection();
  if (!recovered.ok) return recovered;
  std::string sessionId;
  const auto pending = resolvePendingStreamActivation(sessionId);
  if (!pending.ok || sessionId.empty()) return pending;
  return activateReadyStreamMap(sessionId, onProgress, onRecovery, recoveryContext);
}

InstallStatus MapTransferInstaller::settleSelectionStreamMaps() const try {
  // An interrupted switch belongs to journal recovery. Operation-backed roots
  // keep their ready state until finalizeOperation persists the receipt.
  if (hasInterruptedActivation()) return {true, "stream_settle_deferred", ""};
  struct Workspace { ActiveMapSelection active; ReadyStreamMap ready; std::string pending; };
  const auto workspace = makeActivationWorkspace<Workspace>();
  auto &active = workspace->active;
  auto &ready = workspace->ready;
  auto &pending = workspace->pending;
  if (!readActiveMap(active).ok) return {true, "stream_settle_none", ""};
  const std::string pendingPath = joinPath(storageRoot_, kPendingStreamActivationFile);
  if (!readTextFile(pendingPath, pending, 2048) && !readTextFile(pendingPath + ".bak", pending, 2048))
    pending.clear();
  InstallStatus result{true, "stream_settle_none", ""};
  // The previous map was selected before, so it is just as installed. Once
  // another map is chosen it leaves the pointer, and an unsettled marker would
  // then turn back into pending work that boot activates again. Its failure
  // therefore has its own code, on which a Use or an upload is refused. A
  // selected map whose cleanup fails only becomes the previous one, which the
  // pointer still protects.
  for (const bool previous : {false, true}) {
    const auto &sessionId = previous ? active.previousSessionId : active.sessionId;
    const auto &selectedRoot = previous ? active.previousRoot : active.root;
    if (!safeId(sessionId) || selectedRoot != std::string("/VECTMAP/.maps/") + sessionId)
      continue;
    const std::string root = joinPath(storageRoot_, selectedRoot);
    auto rootState = rootMarkers(root);
    const bool pendingNamesRoot = !pending.empty() && jsonStringValue(pending, "sessionId") == sessionId;
    // Checked before the ready marker, whose read hashes the whole manifest:
    // Saved Maps settles too, and a settled root needs no reads beyond these.
    if (!rootState.unsettledLegacyUpload(pendingNamesRoot))
      continue;
    const bool consumed = rootState.has(root_state::Marker::Consumed);
    if (!readReadyStreamMap(sessionId, ready).ok || !ready.operationID.empty() ||
        ready.root != selectedRoot ||
        ready.mapId != (previous ? active.previousMapId : active.mapId) ||
        ready.manifestReceipt != (previous ? active.previousManifestReceipt : active.manifestReceipt) ||
        ready.signedManifestReceipt !=
            (previous ? active.previousSignedManifestReceipt : active.signedManifestReceipt) ||
        preparationBlocksActivation(ready))
      continue;
    // The same cleanup as an activation of the already selected root. The
    // previous root runs last, so its failure takes precedence.
    if ((!consumed && !markStreamActivationConsumed(ready)) ||
        (pendingNamesRoot && !clearPendingStreamActivation(sessionId)) ||
        !removeTree(joinPath(root, kStreamCheckpointFile)) ||
        !removeTree(joinPath(root, kStreamInstallingFile)))
      result = previous ? fail("stream_settle_previous", "previous map cleanup will retry")
                        : fail("stream_settle_cleanup", "installed map cleanup will retry");
    else if (result.ok)
      result = {true, "stream_installed", ""};
  }
  return result;
} catch (const std::bad_alloc &) {
  return {false, "out_of_memory", ""};
}

InstallStatus MapTransferInstaller::resolvePendingStreamActivation(
    std::string &sessionId) const {
  std::string pending;
  const std::string pendingPath =
      joinPath(storageRoot_, kPendingStreamActivationFile);
  if (!readTextFile(pendingPath, pending, 2048) &&
      !readTextFile(pendingPath + ".bak", pending, 2048)) {
    ActiveMapSelection active;
    const InstallStatus activeStatus = readActiveMap(active);
    const std::string mapsRoot = joinPath(storageRoot_, "/VECTMAP/.maps");
    DIR *directory = ::opendir(mapsRoot.c_str());
    if (directory == nullptr)
      return errno == ENOENT
                 ? InstallStatus{true, "stream_pending_none", ""}
                 : fail("stream_recovery_scan", "could not scan map roots");
    ReadyStreamMap candidate;
    size_t candidates = 0;
    while (struct dirent *entry = ::readdir(directory)) {
      const std::string name = entry->d_name;
      if (name == "." || name == ".." || !safeId(name))
        continue;
      ReadyStreamMap ready;
      if (!readReadyStreamMap(name, ready).ok || preparationBlocksActivation(ready))
        continue;
      const std::string readyRoot = joinPath(mapsRoot, name);
      if (rootMarkerPresent(readyRoot, root_state::Marker::Consumed)) {
        continue;
      }
      if (activeStatus.ok && active.root == ready.root &&
          active.signedManifestReceipt == ready.signedManifestReceipt) {
        continue;
      }
      if (activeStatus.ok && active.previousRoot == ready.root)
        continue;
      candidate = std::move(ready);
      candidates++;
    }
    ::closedir(directory);
    if (candidates == 0)
      return {true, "stream_pending_none", ""};
    if (candidates != 1)
      return fail("stream_ready_ambiguous",
                  "multiple unselected ready map roots require reconciliation");
    pending = std::string("{\"manifestReceipt\":\"") +
              candidate.manifestReceipt + "\",\"mapId\":\"" +
              jsonEscape(candidate.mapId) + "\",\"root\":\"" + candidate.root +
              "\",\"sessionId\":\"" + jsonEscape(candidate.sessionId) +
              "\",\"signedManifestReceipt\":\"" +
              candidate.signedManifestReceipt + "\"}\n";
    if (!writeTextFileAtomic(pendingPath, pending))
      return fail("stream_pending_recovery",
                  "could not restore pending stream activation");
  }
  sessionId = jsonStringValue(pending, "sessionId");
  if (!safeId(sessionId))
    return fail("stream_pending_invalid", "pending stream session is invalid");
  return {true, "ok", ""};
}

InstallStatus MapTransferInstaller::recoverStreamActivationTransaction(
    const std::string &transaction) const {
  struct Workspace {
    ReadyStreamMap ready;
    MapManifest manifest;
    ActiveMapSelection active, selected, rollback;
    std::string sessionId;
    std::string mapId;
    std::string root;
    std::string manifestReceipt;
    std::string signedManifestReceipt;
    std::string previousMapId;
    std::string previousSessionId;
    std::string previousRoot;
    std::string previousManifestReceipt;
    std::string previousSignedManifestReceipt;
    root_state::JournalPhase phase = root_state::JournalPhase::Invalid;
    std::string transactionPath;
    std::string installedRoot;
    MapTargetMetadata transactionTarget;
    MapTargetMetadata previousTarget;
    MapTargetMetadata installedTarget;
  };
  const auto workspace = makeActivationWorkspace<Workspace>();
  workspace->sessionId = jsonStringValue(transaction, "sessionId");
  const auto &sessionId = workspace->sessionId;
  workspace->mapId = jsonStringValue(transaction, "mapId");
  const auto &mapId = workspace->mapId;
  workspace->root = jsonStringValue(transaction, "root");
  const auto &root = workspace->root;
  bool transactionTargetParsed = false;
  workspace->transactionTarget = targetMetadataFromJson(transaction, "", &transactionTargetParsed);
  const auto &transactionTarget = workspace->transactionTarget;
  workspace->manifestReceipt = jsonStringValue(transaction, "manifestReceipt");
  const auto &manifestReceipt = workspace->manifestReceipt;
  workspace->signedManifestReceipt = jsonStringValue(transaction, "signedManifestReceipt");
  const auto &signedManifestReceipt = workspace->signedManifestReceipt;
  workspace->previousMapId = jsonStringValue(transaction, "previousMapId");
  const auto &previousMapId = workspace->previousMapId;
  workspace->previousSessionId = jsonStringValue(transaction, "previousSessionId");
  const auto &previousSessionId = workspace->previousSessionId;
  workspace->previousRoot = jsonStringValue(transaction, "previousRoot");
  const auto &previousRoot = workspace->previousRoot;
  workspace->previousManifestReceipt = jsonStringValue(transaction, "previousManifestReceipt");
  const auto &previousManifestReceipt = workspace->previousManifestReceipt;
  workspace->previousSignedManifestReceipt = jsonStringValue(transaction, "previousSignedManifestReceipt");
  const auto &previousSignedManifestReceipt = workspace->previousSignedManifestReceipt;
  bool previousTargetParsed = false;
  workspace->previousTarget = targetMetadataFromJson(
      transaction, "previous", &previousTargetParsed);
  const auto &previousTarget = workspace->previousTarget;
  workspace->phase = root_state::parseJournalPhase(jsonStringValue(transaction, "phase"));
  const auto &phase = workspace->phase;
  workspace->transactionPath = joinPath(storageRoot_, kActivationTransactionFile);
  const auto &transactionPath = workspace->transactionPath;
  if (!safeId(sessionId) || !safeMapId(mapId) ||
      root != std::string("/VECTMAP/.maps/") + sessionId ||
      !isHexSha256(manifestReceipt) || !isHexSha256(signedManifestReceipt) ||
      !transactionTargetParsed || !targetMetadataValid(transactionTarget) ||
      (!previousRoot.empty() &&
       (!safeActiveRoot(previousRoot) || !safeMapId(previousMapId) ||
        (!previousSessionId.empty() && !safeId(previousSessionId)) ||
        (previousManifestReceipt.empty() !=
         previousSignedManifestReceipt.empty()) ||
         (!previousManifestReceipt.empty() &&
          (!isHexSha256(previousManifestReceipt) ||
          !isHexSha256(previousSignedManifestReceipt))) ||
        (!previousTargetParsed || !targetMetadataValid(previousTarget)))) ||
      (previousRoot.empty() &&
       (!previousMapId.empty() || !previousSessionId.empty() ||
        !previousTargetParsed ||
        !targetMetadataEmpty(previousTarget) ||
        !previousManifestReceipt.empty() ||
        !previousSignedManifestReceipt.empty())) ||
      !root_state::streamJournalAccepts(phase)) {
    return fail("stream_transaction_invalid",
                "stream activation transaction is invalid");
  }
  const auto transactionOperationID=jsonStringValue(transaction,"operationID");
  bool transactionFailed = false;
  if (!transactionOperationID.empty()) {
    const auto operationWorkspace = makeActivationWorkspace<ActivationOperationWorkspace>(
        storageRoot_, operationDeviceID_);
    auto &store = operationWorkspace->store;
    if (store.restore()!=operation::Result::Ok) return fail("operation_storage","operation recovery ledger unavailable");
    for (const auto &record : store.records())
      if (record.identity.operation==transactionOperationID && record.identity.session==sessionId && record.phase==operation::Phase::Failed)
        transactionFailed = true;
  }
  if (transactionFailed) return finalizeOperation(sessionId,transactionOperationID);
  auto &ready = workspace->ready;
  InstallStatus readyStatus = readReadyStreamMap(sessionId, ready);
  const bool allowSustainedRollback = transactionOperationID.empty();
  bool persistentReadError = false;
  if (readyStatus.code == "stream_ready_read") {
    if (!allowSustainedRollback ||
        !noteSustainedReadFailure(ReadFailureKind::TransactionNewPayload, root,
                                  lastReadError))
      return fail("active_read", readyStatus.message);
    persistentReadError = true;
  }
  if (readyStatus.ok && preparationBlocksActivation(ready))
    return fail("operation_prepared_uncommitted","prepared map requires its own explicit commit");
  if (readyStatus.ok && !ready.operationID.empty() &&
      !acceptedMapOperation(storageRoot_, operationDeviceID_, ready.operationID,
                            ready.sessionId, ready.manifestReceipt, ready.signedManifestReceipt))
    return fail("operation_not_accepted", "map operation authorization requires reconciliation");
  auto &installedManifest = workspace->manifest;
  const InstallStatus installedStatus =
      readyStatus.ok ? readInstalledManifest(root, installedManifest, &manifestReceipt)
                     : InstallStatus{};
  const bool installedReadError =
      installedStatus.code == "installed_root_read" ||
      installedStatus.code == "installed_manifest_read";
  if (installedReadError) {
    if (!allowSustainedRollback ||
        !noteSustainedReadFailure(ReadFailureKind::TransactionNewPayload, root,
                                  lastReadError))
      return fail("active_read", installedStatus.message);
    persistentReadError = true;
  }
  workspace->installedTarget = targetMetadata(installedManifest);
  const auto &installedTarget = workspace->installedTarget;
  const bool metadataMatches =
      readyStatus.ok && installedStatus.ok && ready.mapId == mapId &&
      ready.root == root && installedManifest.mapId == mapId &&
      ready.manifestReceipt == manifestReceipt &&
      ready.signedManifestReceipt == signedManifestReceipt &&
      (targetMetadataEmpty(transactionTarget) ||
       targetMetadataMatches(transactionTarget, installedTarget));
  const RootCheck payloadCheck =
      metadataMatches ? checkStreamPayload(root, installedManifest)
                      : RootCheck::MissingOrInvalid;
  // Predecessor verification can read a second large manifest.
  std::vector<ManifestFile>().swap(installedManifest.files);
  if (payloadCheck == RootCheck::IoError) {
    if (!allowSustainedRollback ||
        !noteSustainedReadFailure(ReadFailureKind::TransactionNewPayload, root,
                                  lastReadError))
      return fail("active_read", "installed map payload could not be read");
    persistentReadError = true;
  } else if (!persistentReadError) {
    clearSustainedReadFailure(ReadFailureKind::TransactionNewPayload, root);
  }
  if (!metadataMatches || payloadCheck != RootCheck::Ready) {
    auto &active = workspace->active;
    InstallStatus activeStatus = readActiveMap(active);
    bool quarantineUnreadablePrimary = false;
    if (activeStatus.code == "active_read") {
      if (!allowSustainedRollback ||
          !noteSustainedReadFailure(ReadFailureKind::ActivePointer,
                                    kActiveMapFile, lastReadError))
        return activeStatus;
      quarantineUnreadablePrimary = true;
      activeStatus = fail("active_invalid", "active map metadata is persistently unreadable");
    } else {
      clearSustainedReadFailure(ReadFailureKind::ActivePointer, kActiveMapFile);
    }
    const bool lostPointer = !activeStatus.ok &&
        (activeStatus.code == "active_invalid" ||
         (activeStatus.code == "active_missing" && !previousRoot.empty()));
    if (lostPointer || (activeStatus.ok && active.root == root)) {
      const auto previousCheck = previousRoot.empty()
          ? RootCheck::MissingOrInvalid
          : checkRecoveryPredecessor(previousRoot, previousMapId,
                                     previousManifestReceipt, previousSignedManifestReceipt,
                                     persistentReadError, allowSustainedRollback);
      if (previousCheck == RootCheck::IoError)
        return fail("active_read", "previous map root could not be read");
      if (lostPointer && previousCheck != RootCheck::Ready && !persistentReadError)
        return fail("stream_transaction_recovery",
                    "invalid active pointer and no verified previous map");
      if (quarantineUnreadablePrimary &&
          !quarantineUnreadableFileByRename(joinPath(storageRoot_, kActiveMapFile)))
        return fail("stream_transaction_recovery",
                    "could not preserve unreadable active map metadata");
      if (previousCheck == RootCheck::Ready) {
        auto &rollback = workspace->rollback;
        rollback.mapId = previousMapId;
        rollback.sessionId = previousSessionId;
        rollback.root = previousRoot;
        rollback.target = previousTarget;
        rollback.manifestReceipt = previousManifestReceipt;
        rollback.signedManifestReceipt = previousSignedManifestReceipt;
        if (!writeActiveMap(rollback))
          return fail("stream_transaction_recovery",
                      "could not restore previous map selection");
      } else if (!clearActiveMapSelection()) {
        return fail("stream_transaction_recovery",
                    "could not clear invalid stream selection");
      }
    }
    if (persistentReadError) {
      // Preserve the journal and affected root when either map is unreadable.
      if (!quarantineUnreadableBytes(transactionPath, transaction))
        return fail("stream_transaction_recovery",
                    "could not preserve activation journal evidence");
      const std::string installedPath = joinPath(storageRoot_, root);
      auto rootState = rootMarkers(installedPath);
      bool preservedRoot = false;
      if (rootState.has(root_state::Marker::Consumed)) {
        preservedRoot = clearPendingStreamActivation(sessionId);
      } else if (rootState.has(root_state::Marker::LibraryRetained)) {
        preservedRoot = restoreRetainedLibraryVersion(sessionId) &&
                        clearPendingStreamActivation(sessionId);
      } else {
        preservedRoot = quarantineUnreadableStreamRoot(sessionId) &&
                        clearPendingStreamActivation(sessionId);
      }
      const bool cleaned = preservedRoot &&
                           removeTree(transactionPath + ".tmp") &&
                           removeTree(transactionPath + ".bak") &&
                           removeTree(transactionPath);
      return cleaned
                 ? InstallStatus{true, "recovered_rollback",
                                 "rolled back persistently unreadable stream map"}
                 : fail("stream_transaction_cleanup",
                        "could not finish persistent read failure cleanup");
    }
    // A reactivation may have reused completed library bytes. Apply the same
    // protection/retention checks as runtime rollback, including fail-closed
    // handling when the retained completion evidence cannot be verified.
    const bool cleaned = discardUnselectedStreamMap(sessionId).ok &&
                         clearPendingStreamActivation(sessionId) &&
                         removeTree(transactionPath + ".tmp") &&
                         removeTree(transactionPath + ".bak") &&
                         removeTree(transactionPath);
    return cleaned ? InstallStatus{true, "recovered_rollback",
                                   "reconciled invalid ready stream map"}
                   : fail("stream_transaction_cleanup",
                          "could not clean invalid stream transaction");
  }
  auto &selected = workspace->selected;
  selected.mapId = mapId;
  selected.sessionId = sessionId;
  selected.root = root;
  selected.target = installedTarget;
  selected.manifestReceipt = manifestReceipt;
  selected.signedManifestReceipt = signedManifestReceipt;
  if (!previousRoot.empty()) {
    selected.previousMapId = previousMapId;
    selected.previousSessionId = previousSessionId;
    selected.previousRoot = previousRoot;
    selected.previousTarget = previousTarget;
    selected.previousManifestReceipt = previousManifestReceipt;
    selected.previousSignedManifestReceipt = previousSignedManifestReceipt;
  }
  auto &active = workspace->active;
  InstallStatus activeStatus = readActiveMap(active);
  const bool unreadable = activeStatus.code == "active_read";
  if (unreadable &&
      (!allowSustainedRollback || !ready.operationID.empty() ||
       !noteSustainedReadFailure(ReadFailureKind::ActivePointer,
                                 kActiveMapFile, lastReadError)))
    return activeStatus;
  if (!activeStatus.ok &&
      (activeStatus.code == "active_invalid" ||
       ((unreadable || activeStatus.code == "active_missing") && !previousRoot.empty()))) {
    // A pointer that was accepted by the filesystem but cannot be read back
    // must not strand the previous, verified map. Keep the journal intact if
    // rollback cannot be proved or written, so a later recovery can retry.
    const auto previousCheck = previousRoot.empty()
        ? RootCheck::MissingOrInvalid
        : checkRollbackRoot(previousRoot, previousMapId,
                            previousManifestReceipt,
                            previousSignedManifestReceipt);
    if (previousCheck == RootCheck::IoError)
      return fail("active_read", "previous map root could not be read");
    if (previousCheck != RootCheck::Ready) {
      return fail("stream_transaction_recovery",
                  "invalid active pointer and no verified previous map");
    }
    if (unreadable) {
      if (!quarantineUnreadableFileByRename(joinPath(storageRoot_, kActiveMapFile)))
        return fail("stream_transaction_recovery",
                    "could not preserve unreadable active map metadata");
      clearSustainedReadFailure(ReadFailureKind::ActivePointer, kActiveMapFile);
    }
    auto &rollback = workspace->rollback;
    rollback.mapId = previousMapId;
    rollback.sessionId = previousSessionId;
    rollback.root = previousRoot;
    rollback.target = previousTarget;
    rollback.manifestReceipt = previousManifestReceipt;
    rollback.signedManifestReceipt = previousSignedManifestReceipt;
    if (!writeActiveMap(rollback))
      return fail("stream_transaction_recovery",
                  "could not restore previous map after invalid pointer");
    // A reactivation may have reused completed library bytes. Apply the same
    // protection/retention checks as runtime rollback, including fail-closed
    // handling when the retained completion evidence cannot be verified.
    const bool cleaned = discardUnselectedStreamMap(sessionId).ok &&
                         clearPendingStreamActivation(sessionId) &&
                         removeTree(transactionPath + ".tmp") &&
                         removeTree(transactionPath + ".bak") &&
                         removeTree(transactionPath);
    return cleaned ? InstallStatus{true, "recovered_rollback",
                                   "restored previous map after invalid pointer"}
                   : fail("stream_transaction_cleanup",
                          "restored previous map but could not clean transaction");
  }
  // First install with no predecessor. The payload passed verification above.
  // Preserve the damaged pointer, then resume exactly as after a missing file.
  if (unreadable) {
    if (!quarantineUnreadableFileByRename(joinPath(storageRoot_, kActiveMapFile)))
      return fail("stream_transaction_recovery",
                  "could not preserve unreadable active map metadata");
    clearSustainedReadFailure(ReadFailureKind::ActivePointer, kActiveMapFile);
    activeStatus = fail("active_missing", "active map metadata was quarantined");
  }
  if (!previousRoot.empty() && targetMetadataEmpty(selected.previousTarget) &&
      activeStatus.ok) {
    if (active.root == previousRoot)
      selected.previousTarget = active.target;
    else if (active.root == root)
      selected.previousTarget = active.previousTarget;
  }
  const bool alreadySelected =
      activeStatus.ok && active.root == root &&
      active.signedManifestReceipt == signedManifestReceipt;
  const bool previousStillSelected =
      (!activeStatus.ok && activeStatus.code == "active_missing") ||
      (activeStatus.ok && active.root == previousRoot);
  if (alreadySelected) {
    if (!targetMetadataMatches(active.target, selected.target) ||
        !targetMetadataMatches(active.previousTarget,
                               selected.previousTarget)) {
      if (!writeActiveMap(selected))
        return fail("stream_transaction_recovery",
                    "could not refresh stream pointer metadata");
    }
  } else {
    if (!previousStillSelected)
      return fail("stream_transaction_conflict",
                  "another active map replaced the stream transaction");
    if (!writeActiveMap(selected))
      return fail("stream_transaction_recovery",
                  "could not complete stream pointer transaction");
  }
  if (!ready.operationID.empty()) {
    const auto cleaned=finalizeOperation(sessionId,ready.operationID);
    if (cleaned.ok) return cleaned;
    if (cleaned.code!="operation_not_terminal") return cleaned;
    return {true,"operation_selected_pending_renderer",""};
  }
  workspace->installedRoot = joinPath(storageRoot_, root);
  const auto &installedRoot = workspace->installedRoot;
  const bool cleaned =
      markStreamActivationConsumed(ready) &&
      clearPendingStreamActivation(sessionId) &&
      removeTree(joinPath(installedRoot, kStreamCheckpointFile)) &&
      removeTree(joinPath(installedRoot, kStreamInstallingFile)) &&
      removeTree(transactionPath + ".tmp") &&
      removeTree(transactionPath + ".bak") && removeTree(transactionPath);
  return cleaned ? InstallStatus{true, "recovered_commit",
                                 "completed stream map activation"}
                 : fail("stream_transaction_cleanup",
                        "could not finish stream activation cleanup");
}

MapTransferInstaller::RootCheck MapTransferInstaller::checkBackupSelection(
    const ActiveMapSelection &candidate, bool requireFullStreamPayload) const {
  const auto rootCheck = checkActiveRoot(candidate.root);
  if (rootCheck != RootCheck::Ready)
    return rootCheck;

  const std::string rootPath = joinPath(storageRoot_, candidate.root);
  const auto contentsProbe = probeMarker(rootPath, root_state::Marker::ContentsCheck);
  if (contentsProbe == MarkerProbe::IoError)
    return RootCheck::IoError;
  if (contentsProbe == MarkerProbe::Present) {
    const std::string markerPath =
        root_state::markerPath(rootPath, root_state::Marker::ContentsCheck);
    std::string markerText;
    auto markerRead = readBoundedText(markerPath, markerText, 16);
    if (markerRead == TextRead::Missing)
      markerRead = readBoundedText(markerPath + ".bak", markerText, 16);
    if (markerRead == TextRead::Error)
      return RootCheck::IoError;
    if (markerRead == TextRead::Complete &&
        root_state::parseContentsMarker(markerText) ==
            root_state::ContentsState::Damaged)
      return RootCheck::MissingOrInvalid;
  }

  bool isStreamRoot = !candidate.manifestReceipt.empty();
  if (!isStreamRoot && candidate.root != "/VECTMAP") {
    const auto opReady = probeMarker(rootPath, root_state::Marker::OperationReady);
    const auto legacyReady = probeMarker(rootPath, root_state::Marker::Ready);
    if (opReady == MarkerProbe::IoError || legacyReady == MarkerProbe::IoError)
      return RootCheck::IoError;
    isStreamRoot =
        opReady == MarkerProbe::Present || legacyReady == MarkerProbe::Present;
  }

  if (isStreamRoot) {
    const std::string prefix = "/VECTMAP/.maps/";
    if (!startsWith(candidate.root, prefix))
      return RootCheck::MissingOrInvalid;
    const std::string session = candidate.root.substr(prefix.size());
    if (!candidate.sessionId.empty() && candidate.sessionId != session)
      return RootCheck::MissingOrInvalid;
    const auto ready = makeActivationWorkspace<ReadyStreamMap>();
    const auto readyStatus = readReadyStreamMap(session, *ready);
    if (!readyStatus.ok)
      return readyStatus.code == "stream_ready_read"
                 ? RootCheck::IoError
                 : RootCheck::MissingOrInvalid;
    if (ready->root != candidate.root || ready->mapId != candidate.mapId)
      return RootCheck::MissingOrInvalid;
    if (!candidate.manifestReceipt.empty() &&
        (ready->manifestReceipt != candidate.manifestReceipt ||
         ready->signedManifestReceipt != candidate.signedManifestReceipt))
      return RootCheck::MissingOrInvalid;
    if (requireFullStreamPayload) {
      const auto own = makeActivationWorkspace<ActiveMapSelection>();
      own->mapId = candidate.mapId;
      own->sessionId = session;
      own->root = candidate.root;
      own->target = candidate.target;
      own->manifestReceipt = ready->manifestReceipt;
      own->signedManifestReceipt = ready->signedManifestReceipt;
      return checkAnchorSelection(*own, AnchorPayload::Contents);
    }
    return RootCheck::Ready;
  }

  if (candidate.root != "/VECTMAP") {
    const auto opPrepared =
        probeMarker(rootPath, root_state::Marker::OperationPrepared);
    const auto consumed = probeMarker(rootPath, root_state::Marker::Consumed);
    if (opPrepared == MarkerProbe::IoError || consumed == MarkerProbe::IoError)
      return RootCheck::IoError;
    if (opPrepared == MarkerProbe::Present && consumed != MarkerProbe::Present)
      return RootCheck::MissingOrInvalid;
  }

  const std::string manifestPath = joinPath(rootPath, kInstalledManifestFile);
  const auto manifestProbe = probePath(manifestPath, false);
  if (manifestProbe == PathProbe::IoError)
    return RootCheck::IoError;
  if (manifestProbe == PathProbe::WrongType)
    return RootCheck::MissingOrInvalid;
  if (manifestProbe == PathProbe::Present) {
    std::string manifestText;
    const auto manifestRead =
        readBoundedText(manifestPath, manifestText, kMaxManifestBytes);
    if (manifestRead == TextRead::Error)
      return RootCheck::IoError;
    if (manifestRead != TextRead::Complete ||
        jsonStringValue(manifestText, "mapId") != candidate.mapId)
      return RootCheck::MissingOrInvalid;
  }
  return RootCheck::Ready;
}

// Deliberately clear the active selection: remove .bak and .tmp before the
// canonical primary so a power cut after unlinking primary cannot revive a
// rejected or stale backup.
bool MapTransferInstaller::clearActiveMapSelection() const {
  const std::string activePath = joinPath(storageRoot_, kActiveMapFile);
  return removeTree(activePath + ".bak") && removeTree(activePath + ".tmp") &&
         removeTree(activePath);
}

InstallStatus MapTransferInstaller::restoreActiveMapBackup(
    const std::string &activePath, const std::string &activeBackup,
    const std::string &backup) const {
  const std::string tempPath = activePath + ".tmp";
  if (!removeTree(tempPath) || !writeTextFile(tempPath, backup)) {
    removeTree(tempPath);
    return fail("active_recovery", "could not stage active map backup restore");
  }
  if (!removeTree(activePath)) {
    removeTree(tempPath);
    return fail("active_recovery", "could not clear invalid active map metadata");
  }
  if (renameStoragePath(tempPath.c_str(), activePath.c_str()) != 0) {
    removeTree(tempPath);
    return fail("active_recovery", "could not restore active map backup");
  }
  std::string restoredText;
  const auto readback = readBoundedText(activePath, restoredText, kActiveMapBytes);
  if (readback == TextRead::Error)
    return fail("active_read", "restored active map metadata could not be read");
  const auto restored = makeActivationWorkspace<ActiveMapSelection>();
  if (readback != TextRead::Complete || restoredText != backup ||
      !parseActiveMapText(restoredText, *restored).ok) {
    removeTree(activePath);
    return fail("active_recovery",
                "restored active map metadata failed verification");
  }
  if (!removeTree(activeBackup))
    return fail("active_recovery",
                "could not clear restored active map backup");
  return {true, "recovered_rollback",
          "restored valid active map metadata backup"};
}

struct MapTransferInstaller::AnchorEvaluation {
  InstallStatus status{true, "selection_anchor_none", ""};
  bool present = false;
  uint64_t ownHighestSequence = 0;
  uint64_t verifiedHighestSequence = 0;
  std::string verifiedSelectionText;
  ActiveMapSelection newestOwnSelection;
  bool hasNewestOwnSelection = false;
};

// When consecutive switches skip pending maps, both anchor slots deliberately
// stay put. Bind the new pointer to that exact generation and board. The
// optional field survives the existing atomic rename to .bak. A checksum is
// evidence of ordering only: recovery must still validate the whole payload.
static std::string anchorGeneration(const std::string &device, uint64_t sequence,
                                    const std::string &selection) {
  const auto bytes = device + "\n" + std::to_string(sequence) + "\n" + selection;
  return sha256Hex(reinterpret_cast<const uint8_t *>(bytes.data()), bytes.size());
}

__attribute__((noinline)) static std::string activeMapText(
    const ActiveMapSelection &selection, const std::string &anchorStamp = {});

static bool selectionPredecessorMatches(const ActiveMapSelection &child,
                                        const ActiveMapSelection &parent) {
  return !parent.root.empty() &&
         child.previousRoot == parent.root &&
         child.previousMapId == parent.mapId &&
         child.previousSessionId == parent.sessionId &&
         child.previousManifestReceipt == parent.manifestReceipt &&
         child.previousSignedManifestReceipt == parent.signedManifestReceipt &&
         targetMetadataMatches(child.previousTarget, parent.target);
}

InstallStatus MapTransferInstaller::recoverActiveSelection() const {
  const std::string activePath = joinPath(storageRoot_, kActiveMapFile);
  const std::string activeBackup = activePath + ".bak";
  struct Workspace {
    ActiveMapSelection selected;
    ActiveMapSelection rollback;
    ActiveMapSelection backupSelected;
    AnchorEvaluation anchor;
    std::string backup;
  };
  const auto workspace = makeActivationWorkspace<Workspace>();
  auto &selected = workspace->selected;
  const InstallStatus active = readActiveMap(selected);
  bool unreadablePrimary = false;
  if (!active.ok && active.code != "active_missing" &&
      active.code != "active_invalid") {
    if (active.code != "active_read" ||
        !noteSustainedReadFailure(ReadFailureKind::ActivePointer,
                                  kActiveMapFile, lastReadError))
      return active;
    unreadablePrimary = true;
  } else {
    clearSustainedReadFailure(ReadFailureKind::ActivePointer, kActiveMapFile);
  }

  if (active.ok) {
    const auto rootCheck = checkActiveRoot(selected.root);
    if (rootCheck == RootCheck::Ready) {
      clearSustainedReadFailure(ReadFailureKind::ActiveRoot, selected.root);
      if (!selected.previousRoot.empty())
        clearSustainedReadFailure(ReadFailureKind::RollbackRoot, selected.previousRoot);
      return {true, "ok", ""};
    }
    bool persistentReadError = false;
    if (rootCheck == RootCheck::IoError) {
      if (!noteSustainedReadFailure(ReadFailureKind::ActiveRoot, selected.root,
                                    lastReadError))
        return fail("active_read", "active map root could not be read");
      persistentReadError = true;
    } else {
      clearSustainedReadFailure(ReadFailureKind::ActiveRoot, selected.root);
    }
    if (!selected.previousRoot.empty()) {
      const auto previousCheck = checkRecoveryPredecessor(
          selected.previousRoot, selected.previousMapId,
          selected.previousManifestReceipt,
          selected.previousSignedManifestReceipt, persistentReadError);
      if (previousCheck == RootCheck::IoError)
        return fail("active_read", "previous map root could not be read");
      if (previousCheck == RootCheck::Ready) {
        auto &rollback = workspace->rollback;
        rollback = ActiveMapSelection();
        rollback.mapId = selected.previousMapId;
        rollback.sessionId = selected.previousSessionId;
        rollback.root = selected.previousRoot;
        rollback.target = selected.previousTarget;
        rollback.manifestReceipt = selected.previousManifestReceipt;
        rollback.signedManifestReceipt = selected.previousSignedManifestReceipt;
        if (!writeActiveMap(rollback))
          return fail("active_recovery",
                      "could not restore previous map selection");
        clearRootRecoveryFailures();
        return {true, "recovered_rollback", "restored previous map selection"};
      }
    }
    if (persistentReadError) {
      std::string currentText;
      if (readBoundedText(activePath, currentText, kActiveMapBytes) !=
              TextRead::Complete ||
          !quarantineUnreadableBytes(activePath, currentText))
        return fail("active_recovery",
                    "could not preserve active map metadata after persistent root read failure");
    }
    if (!clearActiveMapSelection()) {
      return fail("active_recovery",
                  "could not clear missing active map selection");
    }
    clearRootRecoveryFailures();
    return {true, "recovered_rollback",
            persistentReadError
                ? "cleared active map selection after persistent root read failure"
                : "cleared missing active map selection"};
  }

  // Authority order for missing, invalid, or persistently unreadable
  // active-map.json:
  // 1. Evaluate independent selection anchors (device-bound, sequenced,
  //    payload-verified). Hard anchor errors (unreadable/oversized slot, newer
  //    schema, conflict, foreign-newer device, non-sustained target I/O) fail
  //    closed without altering primary or backup evidence.
  // 2. When a fully verified active-map.json.bak proves lineage from
  //    the newest own anchor (e.g. rapid switches while contents checks are
  //    pending), prefer that newer verified backup over the older anchor.
  //    Otherwise, a verified anchor wins over any unlinked/stale backup.
  // 3. When no verified anchor applies, restore a validated .bak atomically
  //    via .tmp so interrupted writes/restores remain restartable.
  // 4. Confirmed unrecoverable: preserve any persistently unreadable file via
  //    quarantine and clear only confirmed-invalid/stale state.
  auto &anchorEval = workspace->anchor;
  evaluateSelectionAnchors(anchorEval);
  if (!anchorEval.status.ok)
    return anchorEval.status;

  auto &backup = workspace->backup;
  auto &backupSelected = workspace->backupSelected;
  const auto backupRead = readBoundedText(activeBackup, backup, kActiveMapBytes);
  bool quarantineUnreadableBackup = false;
  bool backupCandidateReady = false;
  bool backupSupersedesAnchor = false;
  if (backupRead == TextRead::Error) {
    if (!noteSustainedReadFailure(ReadFailureKind::ActiveBackup, activeBackup,
                                  lastReadError))
      return fail("active_read", "active map backup could not be read");
    quarantineUnreadableBackup = true;
  } else {
    clearSustainedReadFailure(ReadFailureKind::ActiveBackup, activeBackup);
    if (backupRead == TextRead::Complete &&
        parseActiveMapText(backup, backupSelected).ok) {
      if (anchorEval.verifiedHighestSequence > 0) {
        const bool lineageProven =
            anchorEval.hasNewestOwnSelection &&
            !backupSelected.manifestReceipt.empty() &&
            !backupSelected.signedManifestReceipt.empty() &&
            backupSelected.root != anchorEval.newestOwnSelection.root &&
            (selectionPredecessorMatches(backupSelected,
                                         anchorEval.newestOwnSelection) ||
             (anchorEval.verifiedHighestSequence == anchorEval.ownHighestSequence &&
              !backupSelected.previousRoot.empty() &&
              backup == activeMapText(backupSelected, anchorGeneration(
                  operationDeviceID_, anchorEval.ownHighestSequence,
                  anchorEval.verifiedSelectionText))));
        if (lineageProven) {
          const auto backupCheck =
              checkBackupSelection(backupSelected, true);
          if (backupCheck == RootCheck::IoError) {
            if (!noteSustainedReadFailure(ReadFailureKind::ActiveBackup,
                                          backupSelected.root, lastReadError))
              return fail("active_read",
                          "active map backup root could not be read");
          } else {
            clearSustainedReadFailure(ReadFailureKind::ActiveBackup,
                                      backupSelected.root);
            if (backupCheck == RootCheck::Ready) {
              backupCandidateReady = true;
              backupSupersedesAnchor = true;
            }
          }
        }
      } else {
        const auto backupCheck = checkBackupSelection(
            backupSelected,
            anchorEval.status.code == "selection_anchor_unusable");
        if (backupCheck == RootCheck::IoError) {
          if (!noteSustainedReadFailure(ReadFailureKind::ActiveBackup,
                                        backupSelected.root, lastReadError))
            return fail("active_read",
                        "active map backup root could not be read");
          quarantineUnreadableBackup = true;
        } else {
          clearSustainedReadFailure(ReadFailureKind::ActiveBackup,
                                    backupSelected.root);
          if (backupCheck == RootCheck::Ready)
            backupCandidateReady = true;
        }
      }
    }
  }

  if (unreadablePrimary) {
    if (!quarantineUnreadableFileByRename(activePath))
      return fail("active_recovery",
                  "could not preserve unreadable active map metadata");
    clearSustainedReadFailure(ReadFailureKind::ActivePointer, kActiveMapFile);
  }

  // These attempts belong to this selection. A subsequent incident involving
  // the same roots must get its own retries after a successful restore.
  const auto restored = [this](InstallStatus result) {
    if (result.ok)
      clearRootRecoveryFailures();
    return result;
  };
  if (backupSupersedesAnchor)
    return restored(restoreActiveMapBackup(activePath, activeBackup, backup));

  if (anchorEval.verifiedHighestSequence > 0) {
    if (quarantineUnreadableBackup &&
        !quarantineUnreadableFileByRename(activeBackup))
      return fail("active_recovery",
                  "could not preserve unreadable active map backup");
    return restored(commitSelectionAnchor(anchorEval.verifiedSelectionText));
  }

  if (backupCandidateReady)
    return restored(restoreActiveMapBackup(activePath, activeBackup, backup));

  if (quarantineUnreadableBackup) {
    if (!quarantineUnreadableFileByRename(activeBackup))
      return fail("active_recovery",
                  "could not preserve unreadable active map backup");
    clearSustainedReadFailure(ReadFailureKind::ActiveBackup, activeBackup);
    if (!backupSelected.root.empty())
      clearSustainedReadFailure(ReadFailureKind::ActiveBackup, backupSelected.root);
  }

  if (unreadablePrimary) {
    if (!removeTree(activeBackup) || !removeTree(activePath + ".tmp"))
      return fail("active_recovery",
                  "could not clear invalid active map metadata backup");
    return {true, "recovered_rollback",
            "quarantined persistently unreadable active map metadata"};
  }

  if (active.code == "active_invalid") {
    if (!clearActiveMapSelection())
      return fail("active_recovery",
                  "could not clear invalid active map metadata");
    return {true, "recovered_rollback",
            "cleared invalid active map metadata"};
  }

  if (backupRead != TextRead::Missing) {
    if (!removeTree(activeBackup) || !removeTree(activePath + ".tmp"))
      return fail("active_recovery",
                  "could not clear invalid active map backup");
    return anchorEval.status.code == "selection_anchor_unusable"
               ? anchorEval.status
               : InstallStatus{true, "recovered_rollback",
                               "cleared invalid active map metadata backup"};
  }
  if (anchorEval.status.code == "selection_anchor_unusable")
    return anchorEval.status;
  return {true, "ok", ""};
}

InstallStatus MapTransferInstaller::recoverInterruptedActivation() const {
  const std::string transactionPath =
      joinPath(storageRoot_, kActivationTransactionFile);
  std::string transaction;
  const auto read =
      readBoundedText(transactionPath, transaction, kActivationTransactionBytes);
  if (read == TextRead::Error || read == TextRead::Oversized)
    return fail("transaction_recovery", "activation journal is unreadable");
  if (read == TextRead::Missing) {
    const std::string backupPath = transactionPath + ".bak";
    // Inspect the backup in place. Never replace unreadable/foreign evidence
    // merely to choose a parser; the actual recovery inventories all variants.
    const auto backupRead =
        readBoundedText(backupPath, transaction, kActivationTransactionBytes);
    if (backupRead == TextRead::Missing) {
      // A temporary alone was never published: activation writes its journal
      // before any other mutation, and the pending intent resumes the work.
      removeTree(transactionPath + ".tmp");
      return recoverActiveSelection();
    }
    if (backupRead != TextRead::Complete) {
      return fail("transaction_recovery",
                  "could not recover map activation journal");
    }
  }

  const auto recovered = dispatchActivationRecovery(transaction);
  if (recovered.ok)
    clearRootRecoveryFailures();
  return recovered;
}

InstallStatus MapTransferInstaller::dispatchActivationRecovery(const std::string &transaction) const {
  if (jsonUintValue(transaction, "protocolVersion") == 2) {
    const auto recovered=recoverStreamActivationTransaction(transaction);
    if (recovered.code!="stream_transaction_invalid") return recovered;
    const auto terminal=recoverTerminalSelection();
    return terminal.code=="operation_recovery_none" ? recovered : terminal;
  }

  if (jsonUintValue(transaction,"protocolVersion")>2)
    return fail("transaction_recovery","activation journal requires newer firmware");
  const bool ledger=fileExists(joinPath(storageRoot_,"/VECTMAP/.operations-v1-0")) ||
      fileExists(joinPath(storageRoot_,"/VECTMAP/.operations-v1-1"));
  // Only signed or durable evidence needs an owner. Other unreadable bytes keep
  // the legacy recovery, which verifies or rolls back the selection and clears
  // the journal instead of blocking every later activation. That recovery
  // deletes every journal version, so a damaged primary must not hide
  // evidence that only its backup or temporary still holds.
  if (ledger || journalNeedsOwner(transaction) || journalVersionsNeedOwner()) {
    const auto terminal=recoverTerminalSelection();
    if (terminal.code!="operation_recovery_none") return terminal;
    // A verified predecessor restores availability, not ownership of this
    // unknown journal. Preserve it rather than routing torn v2 bytes to legacy.
    return fail("transaction_recovery","activation journal has no verified recovery authority");
  }

  // Dispatch before reserving any legacy recovery locals on the v2 path.
  return recoverLegacyActivationTransaction(transaction);
}

bool MapTransferInstaller::journalNeedsOwner(const std::string &transaction) const {
  const auto root=jsonStringValue(transaction,"root");
  return jsonUintValue(transaction,"protocolVersion")>=2 ||
      !jsonStringValue(transaction,"manifestReceipt").empty() ||
      !jsonStringValue(transaction,"signedManifestReceipt").empty() ||
      !jsonStringValue(transaction,"operationID").empty() ||
      (safeActiveRoot(root) &&
       (fileExists(joinPath(joinPath(storageRoot_,root),".operation-ready")) ||
        fileExists(joinPath(joinPath(storageRoot_,root),".operation-prepared"))));
}

bool MapTransferInstaller::journalVersionsNeedOwner() const {
  const auto path=joinPath(storageRoot_,kActivationTransactionFile);
  const struct { std::string path; bool published; } versions[]={
      {path,true},{path+".bak",true},{path+".tmp",false}};
  std::string bytes;
  for (const auto &version:versions) {
    if (!fileExists(version.path)) continue;
    // A published version that cannot be read is ambiguous evidence. A
    // temporary was never published and carries no committed state.
    if (!readTextFile(version.path,bytes,kActivationTransactionBytes)) {
      if (version.published) return true;
    } else if (journalNeedsOwner(bytes)) {
      return true;
    }
  }
  return false;
}

InstallStatus MapTransferInstaller::recoverLegacyActivationTransaction(
    const std::string &transaction) const {
  const auto transactionPath = joinPath(storageRoot_, kActivationTransactionFile);
  const auto activePath = joinPath(storageRoot_, kActiveMapFile);

  const std::string sessionId = jsonStringValue(transaction, "sessionId");
  const std::string mapId = jsonStringValue(transaction, "mapId");
  const std::string root = jsonStringValue(transaction, "root");
  bool transactionTargetParsed = false;
  const MapTargetMetadata transactionTarget =
      targetMetadataFromJson(transaction, "", &transactionTargetParsed);
  const std::string previousMapId =
      jsonStringValue(transaction, "previousMapId");
  const std::string previousSessionId =
      jsonStringValue(transaction, "previousSessionId");
  const std::string previousRoot = jsonStringValue(transaction, "previousRoot");
  const std::string previousManifestReceipt =
      jsonStringValue(transaction, "previousManifestReceipt");
  const std::string previousSignedManifestReceipt =
      jsonStringValue(transaction, "previousSignedManifestReceipt");
  bool previousTargetParsed = false;
  const MapTargetMetadata previousTarget = targetMetadataFromJson(
      transaction, "previous", &previousTargetParsed);
  const auto phase = root_state::parseJournalPhase(jsonStringValue(transaction, "phase"));
  if (!safeId(sessionId) || !safeMapId(mapId) || !safeActiveRoot(root) ||
      !transactionTargetParsed || !targetMetadataValid(transactionTarget) ||
      (!previousRoot.empty() &&
       (!safeActiveRoot(previousRoot) || !safeMapId(previousMapId) ||
        (!previousSessionId.empty() && !safeId(previousSessionId)) ||
        (previousManifestReceipt.empty() !=
         previousSignedManifestReceipt.empty()) ||
         (!previousManifestReceipt.empty() &&
          (!isHexSha256(previousManifestReceipt) ||
          !isHexSha256(previousSignedManifestReceipt))) ||
        (!previousTargetParsed || !targetMetadataValid(previousTarget)))) ||
      (previousRoot.empty() &&
       (!previousTargetParsed || !targetMetadataEmpty(previousTarget))) ||
      !root_state::archiveJournalAccepts(phase)) {
    const auto clearInvalidTransaction = [&]() {
      return removeTree(transactionPath + ".bak") &&
             removeTree(transactionPath + ".tmp") &&
             removeTree(transactionPath);
    };
    ActiveMapSelection selected;
    InstallStatus active = readActiveMap(selected);
    bool unreadablePrimary = false;
    if (active.code == "active_read") {
      if (!noteSustainedReadFailure(ReadFailureKind::ActivePointer,
                                    kActiveMapFile, lastReadError))
        return active;
      unreadablePrimary = true;
    } else {
      clearSustainedReadFailure(ReadFailureKind::ActivePointer, kActiveMapFile);
    }
    if (active.ok && selected.root != "/VECTMAP") {
      MapManifest installed;
      const auto installedStatus = readInstalledManifest(selected.root, installed);
      bool persistentReadError = false;
      const bool installedReadError =
          installedStatus.code == "installed_root_read" ||
          installedStatus.code == "installed_manifest_read";
      if (installedReadError) {
        if (!noteSustainedReadFailure(ReadFailureKind::TransactionNewPayload,
                                      selected.root, lastReadError))
          return fail("active_read", installedStatus.message);
        persistentReadError = true;
      }
      const RootCheck contentsCheck =
          (!installedReadError && installedStatus.ok &&
           installed.mapId == selected.mapId)
              ? checkInstalledMapContents(selected.root, installed, false)
              : RootCheck::MissingOrInvalid;
      if (contentsCheck == RootCheck::IoError) {
        if (!noteSustainedReadFailure(ReadFailureKind::TransactionNewPayload,
                                      selected.root, lastReadError))
          return fail("active_read", "installed map contents could not be read");
        persistentReadError = true;
      } else if (!persistentReadError) {
        clearSustainedReadFailure(ReadFailureKind::TransactionNewPayload,
                                  selected.root);
      }
      if (contentsCheck == RootCheck::Ready) {
        if (!clearInvalidTransaction())
          return fail("transaction_invalid",
                      "could not clear invalid map activation transaction");
        return {true, "recovered_commit",
                "verified selected map after clearing invalid transaction"};
      }
      if (!selected.previousRoot.empty()) {
        const auto previousCheck = checkRecoveryPredecessor(
            selected.previousRoot, selected.previousMapId,
            selected.previousManifestReceipt,
            selected.previousSignedManifestReceipt, persistentReadError);
        if (previousCheck == RootCheck::IoError)
          return fail("active_read", "previous map root could not be read");
        if (previousCheck == RootCheck::Ready) {
          if (persistentReadError &&
              !quarantineUnreadableBytes(transactionPath, transaction))
            return fail("transaction_recovery",
                        "could not preserve invalid activation transaction");
          ActiveMapSelection rollback;
          rollback.mapId = selected.previousMapId;
          rollback.sessionId = selected.previousSessionId;
          rollback.root = selected.previousRoot;
          rollback.target = selected.previousTarget;
          rollback.manifestReceipt = selected.previousManifestReceipt;
          rollback.signedManifestReceipt = selected.previousSignedManifestReceipt;
          if (!writeActiveMap(rollback))
            return fail(
                "transaction_recovery",
                "could not restore previous map after invalid transaction");
          if (!clearInvalidTransaction())
            return fail("transaction_invalid",
                        "could not clear invalid map activation transaction");
          if (!persistentReadError &&
              !removeTree(joinPath(storageRoot_, selected.root)))
            return fail(
                "transaction_cleanup",
                "restored previous map but could not remove invalid version");
          return {true, "recovered_rollback",
                  persistentReadError
                      ? "restored previous map after persistent read failure"
                      : "restored previous map after invalid transaction"};
        }
      }
      if (persistentReadError &&
          !quarantineUnreadableBytes(transactionPath, transaction))
        return fail("transaction_recovery",
                    "could not preserve invalid activation transaction");
      if (!clearActiveMapSelection()) {
        return fail("transaction_recovery",
                    "could not clear invalid selected map metadata");
      }
      if (!clearInvalidTransaction() ||
          (!persistentReadError &&
           !removeTree(joinPath(storageRoot_, selected.root)))) {
        return fail("transaction_recovery",
                    "could not clear unverifiable map transaction");
      }
      return {true, "recovered_rollback",
              persistentReadError
                  ? "cleared unverifiable selection after persistent read failure"
                  : "discarded unverifiable map after invalid transaction"};
    }
    if (unreadablePrimary &&
        !quarantineUnreadableBytes(transactionPath, transaction))
      return fail("transaction_recovery",
                  "could not preserve invalid activation transaction");
    if (!clearInvalidTransaction())
      return fail("transaction_invalid",
                  "could not clear invalid map activation transaction");
    InstallStatus recovered = recoverActiveSelection();
    if (!recovered.ok)
      return recovered;
    return {true, "recovered_rollback",
            "cleared invalid map activation transaction"};
  }

  std::string pendingArchiveSessionId;
  const bool preserveStagedArchive =
      readPendingArchiveActivation(pendingArchiveSessionId) &&
      pendingArchiveSessionId == sessionId &&
      fileExists(stagedArchivePath(sessionId));

  ActiveMapSelection active;
  InstallStatus activeStatus = readActiveMap(active);
  bool quarantineUnreadablePrimary = false;
  if (activeStatus.code == "active_read") {
    if (!noteSustainedReadFailure(ReadFailureKind::ActivePointer,
                                  kActiveMapFile, lastReadError))
      return activeStatus;
    quarantineUnreadablePrimary = true;
    activeStatus = fail("active_invalid", "active map metadata is persistently unreadable");
  } else {
    clearSustainedReadFailure(ReadFailureKind::ActivePointer, kActiveMapFile);
  }
  const bool activePointsToNewRoot = activeStatus.ok && active.root == root;
  const bool selectedNewRoot = activePointsToNewRoot && active.mapId == mapId &&
                               active.sessionId == sessionId;
  MapManifest installedManifest;
  const InstallStatus installedStatus =
      selectedNewRoot ? readInstalledManifest(root, installedManifest)
                      : InstallStatus{};
  bool persistentReadError = false;
  const bool installedReadError =
      installedStatus.code == "installed_root_read" ||
      installedStatus.code == "installed_manifest_read";
  if (installedReadError) {
    if (!noteSustainedReadFailure(ReadFailureKind::TransactionNewPayload, root,
                                  lastReadError))
      return fail("active_read", installedStatus.message);
    persistentReadError = true;
  }
  const bool metadataMatches =
      !installedReadError && selectedNewRoot && installedStatus.ok &&
      installedManifest.mapId == mapId &&
      (targetMetadataEmpty(transactionTarget) ||
       targetMetadataMatches(transactionTarget,
                             targetMetadata(installedManifest)));
  const RootCheck contentsCheck =
      metadataMatches
          ? checkInstalledMapContents(root, installedManifest, false)
          : RootCheck::MissingOrInvalid;
  if (contentsCheck == RootCheck::IoError) {
    if (!noteSustainedReadFailure(ReadFailureKind::TransactionNewPayload, root,
                                  lastReadError))
      return fail("active_read", "installed map contents could not be read");
    persistentReadError = true;
  } else if (!persistentReadError && selectedNewRoot) {
    clearSustainedReadFailure(ReadFailureKind::TransactionNewPayload, root);
  }
  if (contentsCheck == RootCheck::Ready) {
    const MapTargetMetadata installedTarget = targetMetadata(installedManifest);
    bool pointerUpdated = true;
    if (!targetMetadataMatches(active.target, installedTarget) ||
        (targetMetadataEmpty(active.previousTarget) &&
         !targetMetadataEmpty(previousTarget))) {
      active.target = installedTarget;
      if (targetMetadataEmpty(active.previousTarget))
        active.previousTarget = previousTarget;
      pointerUpdated = writeActiveMap(active);
    }
    const bool cleanupComplete =
        pointerUpdated &&
        (preserveStagedArchive || removeTree(stagingRoot(sessionId))) &&
        removeTree(activePath + ".bak") && removeTree(activePath + ".tmp") &&
        removeTree(transactionPath + ".bak") &&
        removeTree(transactionPath + ".tmp");
    if (!cleanupComplete || !removeTree(transactionPath))
      return fail("transaction_cleanup", "could not finish map commit cleanup");
    return {true, "recovered_commit", "completed interrupted map commit"};
  }

  bool restoredPrevious = false;
  if ((!activeStatus.ok || activePointsToNewRoot) && !previousRoot.empty()) {
    const auto previousCheck = checkRecoveryPredecessor(
        previousRoot, previousMapId, previousManifestReceipt,
        previousSignedManifestReceipt, persistentReadError);
    if (previousCheck == RootCheck::IoError)
      return fail("active_read", "previous map root could not be read");
    if (previousCheck == RootCheck::Ready) {
      if (quarantineUnreadablePrimary) {
        if (!quarantineUnreadableFileByRename(activePath))
          return fail("transaction_recovery",
                      "could not preserve unreadable active map metadata");
        quarantineUnreadablePrimary = false;
      }
      ActiveMapSelection rollback;
      rollback.mapId = previousMapId;
      rollback.sessionId = previousSessionId;
      rollback.root = previousRoot;
      rollback.target = previousTarget;
      rollback.manifestReceipt = previousManifestReceipt;
      rollback.signedManifestReceipt = previousSignedManifestReceipt;
      if (!writeActiveMap(rollback))
        return fail("transaction_recovery",
                    "could not restore previous map selection");
      restoredPrevious = true;
    }
  }

  if (persistentReadError &&
      !quarantineUnreadableBytes(transactionPath, transaction))
    return fail("transaction_recovery",
                "could not preserve activation transaction evidence");
  if (quarantineUnreadablePrimary) {
    if (!quarantineUnreadableFileByRename(activePath))
      return fail("transaction_recovery",
                  "could not preserve unreadable active map metadata");
    quarantineUnreadablePrimary = false;
  }

  const bool discardInvalidActive = !activeStatus.ok &&
                                    activeStatus.code == "active_invalid" &&
                                    !restoredPrevious;
  const bool discardIncompleteSelection =
      activePointsToNewRoot && !restoredPrevious;
  const bool clearSelection =
      discardInvalidActive || discardIncompleteSelection;
  const bool cleanupComplete =
      (!clearSelection || clearActiveMapSelection()) &&
      (persistentReadError ||
       removeTree(joinPath(storageRoot_, root))) &&
      (preserveStagedArchive || removeTree(stagingRoot(sessionId))) &&
      (clearSelection ||
       (removeTree(activePath + ".bak") && removeTree(activePath + ".tmp"))) &&
      removeTree(transactionPath + ".bak") &&
      removeTree(transactionPath + ".tmp");
  if (!cleanupComplete || !removeTree(transactionPath))
    return fail("transaction_cleanup",
                "could not clear interrupted map version");
  return {true, "recovered_rollback",
          persistentReadError
              ? "rolled back interrupted map activation after persistent read failure"
              : "rolled back interrupted map activation"};
}

InstallStatus
MapTransferInstaller::rollbackActiveMap(const std::string &sessionId) const {
  if (!safeId(sessionId))
    return fail("active_rollback_session", "rollback session is invalid");
  ActiveMapSelection selected;
  const InstallStatus active = readActiveMap(selected);
  if (!active.ok)
    return active;
  if (selected.sessionId != sessionId)
    return fail("active_rollback_conflict",
                "active map no longer matches renderer rollback session");
  std::string operationTransaction;
  if (readTextFile(joinPath(storageRoot_,kActivationTransactionFile),operationTransaction,kActivationTransactionBytes) &&
      jsonUintValue(operationTransaction,"retainedSelection")==1 &&
      jsonStringValue(operationTransaction,"sessionId")==sessionId &&
      jsonStringValue(operationTransaction,"root")==selected.root &&
      jsonStringValue(operationTransaction,"manifestReceipt")==selected.manifestReceipt &&
      jsonStringValue(operationTransaction,"signedManifestReceipt")==selected.signedManifestReceipt &&
      !jsonStringValue(operationTransaction,"operationID").empty()) {
    // This attempt reused verified bytes of the pre-existing selected map.
    // A failed reload must not delete or deselect that previous usable content.
    return {true,"active_retained","retained selection from before same-content attempt"};
  }
  if (selected.previousRoot.empty()) {
    if (!clearActiveMapSelection()) {
      return fail("active_rollback_clear",
                  "could not clear rejected first map selection");
    }
    return {true, "active_cleared",
            "cleared rejected first map selection"};
  }
  const auto rollbackCheck = checkRollbackRoot(
      selected.previousRoot, selected.previousMapId,
      selected.previousManifestReceipt,
      selected.previousSignedManifestReceipt);
  if (rollbackCheck == RootCheck::IoError)
    return fail("active_read", "previous map root could not be read");
  if (rollbackCheck != RootCheck::Ready) {
    return fail("active_rollback_unavailable",
                "previous map is unavailable for renderer rollback");
  }
  ActiveMapSelection rollback;
  rollback.mapId = selected.previousMapId;
  rollback.sessionId = selected.previousSessionId;
  rollback.root = selected.previousRoot;
  rollback.target = selected.previousTarget;
  rollback.manifestReceipt = selected.previousManifestReceipt;
  rollback.signedManifestReceipt = selected.previousSignedManifestReceipt;
  if (!writeActiveMap(rollback))
    return fail("active_rollback_write",
                "could not restore previous active map selection");
  return {true, "active_rolled_back",
          "restored previous map after renderer reload failure"};
}

InstallStatus MapTransferInstaller::discardIncompleteStreamMap(
    const std::string &sessionId) const {
  if (!safeId(sessionId))
    return fail("stream_discard_session", "stream session is invalid");
  const std::string relativeRoot =
      std::string("/VECTMAP/.maps/") + sessionId;
  ActiveMapSelection selected;
  const InstallStatus active = readActiveMap(selected);
  if (active.ok &&
      (selected.root == relativeRoot || selected.previousRoot == relativeRoot ||
       selectionAnchorProtectsRoot(relativeRoot))) {
    return fail("stream_discard_active",
                "cannot discard an active or rollback map root");
  }
  if (!active.ok && active.code != "active_missing")
    return active;
  const std::string root = joinPath(storageRoot_, relativeRoot);
  // Only the legacy `.ready` marker refuses here, as before.
  if (rootMarkerPresent(root, root_state::Marker::Ready)) {
    return fail("stream_discard_ready",
                "cannot discard a ready stream map as incomplete");
  }
  if (!removeTree(root))
    return fail("stream_discard_cleanup",
                "could not remove incomplete stream map root");
  return {true, "stream_discarded", "removed incomplete stream map root"};
}

InstallStatus MapTransferInstaller::discardUnselectedStreamMap(
    const std::string &sessionId) const {
  if (!safeId(sessionId))
    return fail("stream_discard_session", "stream session is invalid");
  const std::string relativeRoot =
      std::string("/VECTMAP/.maps/") + sessionId;
  ActiveMapSelection selected;
  const InstallStatus active = readActiveMap(selected);
  if (active.ok &&
      (selected.root == relativeRoot || selected.previousRoot == relativeRoot ||
       selectionAnchorProtectsRoot(relativeRoot))) {
    return fail("stream_discard_active",
                "cannot discard an active or rollback map root");
  }
  if (!active.ok && active.code != "active_missing")
    return active;

  std::string pending;
  const std::string pendingPath =
      joinPath(storageRoot_, kPendingStreamActivationFile);
  for (const std::string &candidate : {pendingPath, pendingPath + ".bak"}) {
    if (readTextFile(candidate, pending, 2048) &&
        jsonStringValue(pending, "sessionId") != sessionId) {
      return fail("stream_discard_pending_conflict",
                  "another streamed map owns the pending activation marker");
    }
  }
  const auto completedRoot = joinPath(storageRoot_, relativeRoot);
  auto completedState = rootMarkers(completedRoot);
  if (completedState.has(root_state::Marker::Consumed)) {
    return clearPendingStreamActivation(sessionId)
        ? InstallStatus{true, "library_kept", ""}
        : fail("stream_discard_cleanup", "could not clear abandoned activation metadata");
  }
  // A failed same-content reactivation keeps the completed version it reused.
  if (completedState.has(root_state::Marker::LibraryRetained)) {
    if (!restoreRetainedLibraryVersion(sessionId))
      return fail("stream_discard_cleanup", "completed library version restoration must retry");
    return clearPendingStreamActivation(sessionId)
        ? InstallStatus{true, "library_kept", ""}
        : fail("stream_discard_cleanup", "could not clear abandoned activation metadata");
  }
  if (!removeTree(joinPath(storageRoot_, relativeRoot)) ||
      !removeTree(pendingPath) || !removeTree(pendingPath + ".bak") ||
      !removeTree(pendingPath + ".tmp")) {
    return fail("stream_discard_cleanup",
                "could not remove superseded stream map state");
  }
  return {true, "stream_superseded",
          "removed streamed map superseded by archive transfer"};
}

InstallStatus MapTransferInstaller::keepSelectedStreamMap(
    const std::string &sessionId) const {
  if (!safeId(sessionId))
    return fail("stream_discard_session", "stream session is invalid");
  // The same completed-version branches as discard, minus the deletion.
  const auto root = joinPath(storageRoot_, std::string("/VECTMAP/.maps/") + sessionId);
  auto rootState = rootMarkers(root);
  const bool consumed = rootState.has(root_state::Marker::Consumed);
  if (!consumed && (!rootState.has(root_state::Marker::LibraryRetained) ||
                    !restoreRetainedLibraryVersion(sessionId)))
    return fail("stream_keep_unverified", "selected map has no completed version to keep");
  return clearPendingStreamActivation(sessionId)
      ? InstallStatus{true, "library_kept", ""}
      : fail("stream_discard_cleanup", "could not clear abandoned activation metadata");
}

InstallStatus MapTransferInstaller::discardAllUnselectedStreamMaps() const {
  ActiveMapSelection selected;
  const InstallStatus active = readActiveMap(selected);
  if (!active.ok && active.code != "active_missing")
    return active;

  const std::string mapsRoot = joinPath(storageRoot_, "/VECTMAP/.maps");
  DIR *directory = ::opendir(mapsRoot.c_str());
  if (directory == nullptr && errno != ENOENT) {
    return fail("stream_discard_scan",
                "could not scan unselected streamed maps");
  }
  bool cleaned = true;
  if (directory != nullptr) {
    while (struct dirent *entry = ::readdir(directory)) {
      const std::string sessionId = entry->d_name;
      if (sessionId == "." || sessionId == "..")
        continue;
      if (!safeId(sessionId)) {
        cleaned = false;
        continue;
      }
      const std::string relativeRoot =
          std::string("/VECTMAP/.maps/") + sessionId;
      if (relativeRoot == selected.root ||
          relativeRoot == selected.previousRoot || selectionAnchorProtectsRoot(relativeRoot)) {
        continue;
      }
      const std::string root = joinPath(mapsRoot, sessionId);
      if (rootMarkers(root).discardableLegacyStreamState() && !removeTree(root))
        cleaned = false;
    }
    ::closedir(directory);
  }

  const std::string pendingPath =
      joinPath(storageRoot_, kPendingStreamActivationFile);
  cleaned = removeTree(pendingPath) &&
            removeTree(pendingPath + ".bak") &&
            removeTree(pendingPath + ".tmp") && cleaned;
  if (!cleaned) {
    return fail("stream_discard_cleanup",
                "could not remove invalid unselected stream state");
  }
  return {true, "stream_superseded_all",
          "removed unselected streamed map state"};
}

bool MapTransferInstaller::hasInterruptedActivation() const {
  const std::string transactionPath =
      joinPath(storageRoot_, kActivationTransactionFile);
  return !selectionFileMissing(transactionPath) ||
         !selectionFileMissing(transactionPath + ".bak");
}

bool MapTransferInstaller::hasPendingSelectionActivation(
    const ActiveMapSelection &selection) const {
  if (!safeId(selection.sessionId) || !safeActiveRoot(selection.root))
    return false;
  const auto matchesSelection = [&](const std::string &json) {
    return jsonStringValue(json, "sessionId") == selection.sessionId &&
           jsonStringValue(json, "root") == selection.root;
  };
  const std::string transactionPath =
      joinPath(storageRoot_, kActivationTransactionFile);
  std::string text;
  if ((readTextFile(transactionPath, text, kActivationTransactionBytes) ||
       readTextFile(transactionPath + ".bak", text,
                    kActivationTransactionBytes)) &&
      matchesSelection(text)) {
    return true;
  }
  if (selection.root == std::string("/VECTMAP/.maps/") + selection.sessionId) {
    auto markers = rootMarkers(joinPath(storageRoot_, selection.root));
    if (markers.uploadFinished() &&
        !markers.has(root_state::Marker::Consumed)) {
      return true;
    }
  }
  const std::string manualPath =
      joinPath(storageRoot_, kManualSelectionIntentFile);
  if ((readTextFile(manualPath, text, 1024) ||
       readTextFile(manualPath + ".bak", text, 1024)) &&
      matchesSelection(text)) {
    return true;
  }
  return false;
}

InstallStatus
MapTransferInstaller::readActiveMap(ActiveMapSelection &selection) const {
  selection = ActiveMapSelection();
  const std::string activePath = joinPath(storageRoot_, kActiveMapFile);
  std::string text;
  const auto read = readBoundedText(activePath, text, kActiveMapBytes);
  if (read != TextRead::Error)
    clearSustainedReadFailure(ReadFailureKind::ActivePointer, kActiveMapFile);
  if (read == TextRead::Missing)
    return fail("active_missing", "active map metadata is missing");
  if (read == TextRead::Oversized)
    return fail("active_invalid", "active map metadata is oversized");
  if (read == TextRead::Error)
    return fail("active_read", "active map metadata could not be read");
  return parseActiveMapText(text, selection);
}

InstallStatus MapTransferInstaller::parseActiveMapText(
    const std::string &text, ActiveMapSelection &selection) const {
  selection = ActiveMapSelection();
  selection.mapId = jsonStringValue(text, "mapId");
  selection.sessionId = jsonStringValue(text, "sessionId");
  selection.root = jsonStringValue(text, "root");
  bool targetParsed = false;
  selection.target = targetMetadataFromJson(text, "", &targetParsed);
  selection.previousMapId = jsonStringValue(text, "previousMapId");
  selection.previousSessionId = jsonStringValue(text, "previousSessionId");
  selection.previousRoot = jsonStringValue(text, "previousRoot");
  bool previousTargetParsed = false;
  selection.previousTarget =
      targetMetadataFromJson(text, "previous", &previousTargetParsed);
  selection.previousManifestReceipt =
      jsonStringValue(text, "previousManifestReceipt");
  selection.previousSignedManifestReceipt =
      jsonStringValue(text, "previousSignedManifestReceipt");
  selection.manifestReceipt = jsonStringValue(text, "manifestReceipt");
  selection.signedManifestReceipt =
      jsonStringValue(text, "signedManifestReceipt");
  if (selection.root.empty())
    selection.root = "/VECTMAP";
  if (!safeMapId(selection.mapId) || !safeActiveRoot(selection.root) ||
      (!selection.sessionId.empty() && !safeId(selection.sessionId)) ||
      !targetParsed || !targetMetadataValid(selection.target) ||
      (!selection.previousRoot.empty() &&
       (!safeActiveRoot(selection.previousRoot) ||
        !safeMapId(selection.previousMapId) ||
        (!selection.previousSessionId.empty() &&
         !safeId(selection.previousSessionId)) ||
        (selection.previousManifestReceipt.empty() !=
         selection.previousSignedManifestReceipt.empty()) ||
         (!selection.previousManifestReceipt.empty() &&
          (!isHexSha256(selection.previousManifestReceipt) ||
          !isHexSha256(selection.previousSignedManifestReceipt))) ||
        (!previousTargetParsed ||
         !targetMetadataValid(selection.previousTarget)))) ||
      (selection.previousRoot.empty() &&
       (!selection.previousMapId.empty() ||
        !selection.previousSessionId.empty() ||
        !previousTargetParsed ||
        !targetMetadataEmpty(selection.previousTarget) ||
        !selection.previousManifestReceipt.empty() ||
        !selection.previousSignedManifestReceipt.empty())) ||
      (selection.manifestReceipt.empty() !=
       selection.signedManifestReceipt.empty()) ||
      (!selection.manifestReceipt.empty() &&
       (!isHexSha256(selection.manifestReceipt) ||
        !isHexSha256(selection.signedManifestReceipt)))) {
    return fail("active_invalid", "active map metadata is invalid");
  }
  return {true, "ok", ""};
}

InstallStatus MapTransferInstaller::readActiveMapId(std::string &mapId) const {
  ActiveMapSelection selection;
  InstallStatus status = readActiveMap(selection);
  if (status.ok)
    mapId = selection.mapId;
  return status;
}

InstallStatus
MapTransferInstaller::readActiveManifest(MapManifest &manifest) const {
  ActiveMapSelection selection;
  const InstallStatus active = readActiveMap(selection);
  if (!active.ok)
    return active;
  return readInstalledManifest(selection.root, manifest);
}

InstallStatus MapTransferInstaller::readActiveMapContentReceipt(
    ActiveMapSelection &selection, std::string &receipt) const {
  receipt.clear();
  const InstallStatus active = readActiveMap(selection);
  if (!active.ok)
    return active;
  if (!selection.manifestReceipt.empty()) {
    receipt = selection.manifestReceipt;
    return {true, "ok", ""};
  }

  if (!safeActiveRoot(selection.root) || !activeRootExists(selection.root))
    return fail("installed_root", "installed map root is missing");
  if (!readTextFile(joinPath(joinPath(storageRoot_, selection.root),
                             kInstalledReceiptFile),
                    receipt, 64) ||
      !isHexSha256(receipt)) {
    receipt.clear();
    return fail("installed_receipt",
                "installed map verification receipt is missing or invalid");
  }
  std::transform(receipt.begin(), receipt.end(), receipt.begin(), ::tolower);
  return {true, "ok", ""};
}

InstallStatus MapTransferInstaller::readActiveMapPresentation(
    ActiveMapSelection &selection,
    MapPresentationMetadata &presentation) const {
  selection = ActiveMapSelection();
  presentation = MapPresentationMetadata();
  const InstallStatus active = readActiveMap(selection);
  if (!active.ok)
    return active;
  PresentationCursor cursor;
  return resumeActiveMapPresentation(selection, presentation, cursor, nullptr);
}

InstallStatus MapTransferInstaller::resumeActiveMapPresentation(
    const ActiveMapSelection &selection, MapPresentationMetadata &presentation,
    PresentationCursor &cursor, const InventoryYield &shouldYield) const {
  if (!safeActiveRoot(selection.root))
    return fail("installed_root", "installed map root is missing");
  const auto root = joinPath(storageRoot_, selection.root);
  if (!dirExists(root)) return fail("installed_root", "installed map root is missing");
  const bool versioned = selection.root != "/VECTMAP";
  auto markers = rootMarkers(root);
  if (versioned && markers.unusableActiveRoot())
    return fail("installed_root", "installed map root is missing");

  const auto path = joinPath(root, kInstalledManifestFile);
  if (!cursor.primary) cursor.primary = makeActivationWorkspace<ManifestInput>();
  const auto read = resumeManifestInput(path, *cursor.primary, shouldYield);
  if (read.code == "library_deferred") return read;
  if (!read.ok)
    return fail("installed_manifest", "installed map manifest is missing");

  if (versioned && markers.uploadFinished()) {
    // Match activeRootExists: a backup can prove the ready marker. Only the
    // primary can supply presentation fields, and it must independently
    // match the active selection's receipt below.
    const auto session = selection.root.substr(std::strlen("/VECTMAP/.maps/"));
    const auto ready = makeActivationWorkspace<ReadyStreamMap>();
    auto verified = readStreamMapMetadata(session, *ready, false, nullptr,
                                          &cursor.primary->digest);
    if (verified.code == "stream_manifest_receipt" && fileExists(path + ".bak")) {
      if (!cursor.backup) cursor.backup = makeActivationWorkspace<ManifestInput>();
      const auto backup = resumeManifestInput(path + ".bak", *cursor.backup,
                                               shouldYield, false);
      if (backup.code == "library_deferred") return backup;
      if (backup.ok)
        verified = readStreamMapMetadata(session, *ready, false, nullptr,
                                         &cursor.backup->digest);
    }
    if (!verified.ok)
      return fail("installed_root", "installed map root is missing");
  }
  const auto &manifestText = cursor.primary->text;
  if (jsonStringValue(manifestText, "mapId") != selection.mapId) {
    return fail("installed_manifest_identity",
                "installed map manifest does not match active map ID");
  }
  if (!selection.manifestReceipt.empty()) {
    const auto &receipt = cursor.primary->digest;
    std::string expectedReceipt = selection.manifestReceipt;
    std::transform(expectedReceipt.begin(), expectedReceipt.end(),
                   expectedReceipt.begin(), ::tolower);
    if (receipt != expectedReceipt) {
      return fail("installed_manifest_receipt",
                  "installed map manifest does not match active selection");
    }
    presentation.displayName =
        jsonPresentationStringValue(manifestText, "displayName");
    presentation.hasBoundsE7 =
        jsonPresentationBoundsE7(manifestText, presentation.boundsE7);
    if (selection.target.formatVersion == 5 &&
        !map_nearby_coverage::decodeManifest(
            manifestText, presentation.nearbyCoverageBlocks))
    return fail("installed_poi_coverage", "invalid installed coverage");
    return {true, "ok", ""};
  }
  MapManifest manifest;
  const InstallStatus status = validateManifestText(manifestText, manifest);
  if (!status.ok)
    return status;
  presentation.displayName = manifest.displayName;
  presentation.boundsE7 = manifest.boundsE7;
  presentation.hasBoundsE7 = manifest.hasBoundsE7;
  presentation.nearbyCoverageBlocks = manifest.nearbyCoverageBlocks;
  return status;
}

// Keep sub-second timestamps where stat exposes them. POSIX and BSD use
// different member names. FAT can supply only coarse time, so the storage
// owner also invalidates parked progress before mutating a root.
template <typename Stat>
static auto manifestModifiedNanos(const Stat &s, int) -> decltype(s.st_mtim.tv_nsec) {
  return s.st_mtim.tv_nsec;
}

template <typename Stat>
static auto manifestModifiedNanos(const Stat &s, long) -> decltype(s.st_mtimespec.tv_nsec) {
  return s.st_mtimespec.tv_nsec;
}

template <typename Stat>
static long manifestModifiedNanos(const Stat &, ...) { return 0; }

static bool manifestRevision(const std::string &path, MapPresentationRevision &revision) {
  struct stat source{};
  if (::stat(path.c_str(), &source) != 0 || !S_ISREG(source.st_mode) ||
      source.st_size <= 0 || static_cast<uint64_t>(source.st_size) > kMaxManifestBytes)
    return false;
  revision = {static_cast<uint64_t>(source.st_size), source.st_mtime,
              static_cast<uint64_t>(source.st_ino), manifestModifiedNanos(source, 0)};
  return true;
}

bool MapTransferInstaller::readActiveMapPresentationRevision(
    const ActiveMapSelection &selection,
    MapPresentationRevision &revision) const {
  revision = {};
  return safeActiveRoot(selection.root) &&
      manifestRevision(joinPath(joinPath(storageRoot_, selection.root),
                                kInstalledManifestFile), revision);
}

// The renderer and metadata readers share the storage owner. Close the file
// before yielding and never resume an old hash against a different source.
InstallStatus MapTransferInstaller::resumeManifestInput(
    const std::string &path, ManifestInput &cursor,
    const InventoryYield &shouldYield, bool retainText) const {
  constexpr size_t kSliceBytes = 4096;
  const auto invalid = [&] { return fail("library_manifest", "installed map metadata is invalid"); };
  const auto pause = [&] { return shouldYield && shouldYield(); };
  MapPresentationRevision revision;
  if (!manifestRevision(path, revision))
    return cursor.source.empty() ? invalid() : fail("library_changed", "manifest disappeared");
  const auto size = static_cast<size_t>(revision.bytes);
  if (cursor.source.empty()) {
    cursor.source = path;
    cursor.revision = revision;
    if (retainText) cursor.text.resize(size);
  } else if (cursor.source != path || !(cursor.revision == revision)) {
    return fail("library_changed", "manifest changed during verification");
  }

  auto &text = cursor.text;
  if (cursor.read < size) {
    MapReadFile input(path);
    char scratch[kMapMetadataChunkBytes];
    if (cursor.read) input.seek(static_cast<off_t>(cursor.read));
    while (cursor.read < size) {
      auto *out = retainText ? &text[cursor.read] : scratch;
      const auto bytes = std::min(kMapMetadataChunkBytes, size - cursor.read);
      input.read(out, bytes);
      if (!input) return invalid();
      cursor.sha.update(reinterpret_cast<const uint8_t *>(out), bytes);
      cursor.read += bytes;
      if (cursor.read % kSliceBytes == 0) {
        if (storageProgressCallback_) storageProgressCallback_(storageProgressContext_);
        if (cursor.read < size && pause()) return fail("library_deferred", "");
      }
    }
    char trailing;
    input.read(&trailing, 1);
    if (!input.eof()) return invalid();
    cursor.digest = cursor.sha.finalHex();
    if (size > kSliceBytes && pause()) return fail("library_deferred", "");
  }
  return {true, "ok", ""};
}

bool MapTransferInstaller::pruneStagingSessions(
    const std::string &keepSessionId) const {
  if (!safeId(keepSessionId))
    return false;
  const std::string root = joinPath(storageRoot_, "VECTMAP/.staging");
  DIR *dir = ::opendir(root.c_str());
  if (!dir)
    return errno == ENOENT;
  bool ok = true;
  struct dirent *entry = nullptr;
  while ((entry = ::readdir(dir)) != nullptr) {
    const std::string name = entry->d_name;
    if (name == "." || name == ".." || name == keepSessionId)
      continue;
    // The SD card can contain metadata created by another OS or an older
    // firmware. Preserve entries outside our session-id namespace instead of
    // allowing an unrelated file to block a new map upload.
    if (!safeId(name))
      continue;
    if (!removeTree(joinPath(root, name)))
      ok = false;
  }
  ::closedir(dir);
  return ok;
}

bool InstalledMap::contains(int32_t latitudeE7, int32_t longitudeE7) const {
  const auto &b = presentation.boundsE7;
  return presentation.hasBoundsE7 && longitudeE7 >= b[0] &&
      latitudeE7 >= b[1] && longitudeE7 <= b[2] && latitudeE7 <= b[3];
}

const InstalledMap *coveringLibraryMap(const std::vector<InstalledMap> &maps,
    const std::string &currentRoot, int32_t latitudeE7, int32_t longitudeE7,
    const std::vector<std::string> &rejectedSessions) {
  const InstalledMap *best = nullptr;
  int64_t bestArea = INT64_MAX;
  for (const auto &map : maps) {
    if (!map.contains(latitudeE7, longitudeE7)) continue;
    if (map.root == currentRoot) return nullptr;
    if (std::find(rejectedSessions.begin(), rejectedSessions.end(), map.sessionId) != rejectedSessions.end()) continue;
    const auto &b = map.presentation.boundsE7;
    const int64_t area = (int64_t(b[2]) - b[0]) * (int64_t(b[3]) - b[1]);
    if (area < bestArea || (area == bestArea && best && map.sessionId < best->sessionId)) {
      bestArea = area; best = &map;
    }
  }
  return best;
}

InstallStatus MapTransferInstaller::readInstalledMap(
    const std::string &sessionId, InstalledMap &map) const {
  return readCompleteMap(sessionId, map, *makeActivationWorkspace<MapManifest>());
}

InstallStatus MapTransferInstaller::readCompleteMap(
    const std::string &sessionId, InstalledMap &map, MapManifest &manifest) const {
  const auto metadata = readInstalledMapMetadata(sessionId, map, manifest);
  if (!metadata.ok)
    return metadata;
  if (map.contents == root_state::ContentsState::Damaged)
    return fail("library_integrity", "installed map contents are damaged");
  size_t nextFile = 0;
  finishInstalledMapAvailability(map, manifest, nextFile, nullptr);
  if (!map.available)
    return fail("library_file", "installed map file is missing or truncated");
  return metadata;
}

InstallStatus MapTransferInstaller::resumeManifestRead(
    const std::string &path, MetadataRead &cursor, const InventoryYield &shouldYield) const {
  constexpr size_t kSliceBytes = 4096;
  constexpr size_t kFilesPerBatch = 32;
  const auto invalid = [&] { return fail("library_manifest", "installed map metadata is invalid"); };
  const auto pause = [&] { return shouldYield && shouldYield(); };
  const auto input = resumeManifestInput(path, cursor, shouldYield);
  if (!input.ok) return input;
  const auto &text = cursor.text;
  const auto size = text.size();
  // Keep the existing small-manifest path and its field diagnostics. Larger
  // inventories use the same validators, in batches ending between records.
  if (size <= kSliceBytes) {
    if (!validateManifestText(text, cursor.parsed).ok) return invalid();
    return {true, "ok", ""};
  }
  if (!cursor.start) {
    const auto array = text.find('[', jsonKeyPosition(text, "files"));
    if (array == std::string::npos) return invalid();
    cursor.start = cursor.scan = array + 1;
    cursor.boundaries.push_back(cursor.start);
  }
  // Index only batch boundaries. Strings can contain escaped delimiters and
  // records can contain nested objects or arrays. The envelope retains []
  // so looking up top-level fields need not repeatedly scan all file bytes.
  while (cursor.envelope.empty()) {
    const auto limit = std::min(size, cursor.scan + kSliceBytes);
    while (cursor.scan < limit) {
      const auto c = text[cursor.scan++];
      if (cursor.escaped) cursor.escaped = false;
      else if (cursor.quoted && c == '\\') cursor.escaped = true;
      else if (c == '"') cursor.quoted = !cursor.quoted;
      else if (!cursor.quoted) {
        if (c == '{' || c == '[') {
          ++cursor.depth;
        } else if (c == ']' && cursor.depth == 0) {
          const auto end = cursor.scan - 1;
          if (!cursor.fileCount || cursor.fileCount > size / 64) return invalid();
          if (cursor.fileCount % kFilesPerBatch) cursor.boundaries.push_back(end);
          cursor.envelope.assign(text, 0, cursor.start);
          cursor.envelope.append(text, end, std::string::npos);
          const auto fields = readManifestFields(cursor.envelope, cursor.parsed, cursor.fields);
          if (!fields.ok) return invalid();
          cursor.parsed.files.reserve(cursor.fileCount);
          break;
        } else if (c == '}' || c == ']') {
          if (--cursor.depth < 0) return invalid();
          if (!cursor.depth && c == '}') {
            if (++cursor.fileCount > size / 64) return invalid();
            if (cursor.fileCount % kFilesPerBatch == 0)
              cursor.boundaries.push_back(cursor.scan);
          }
        }
      }
    }
    if (cursor.scan == size && cursor.envelope.empty()) return invalid();
    if (pause()) return fail("library_deferred", "");
  }
  while (cursor.batch + 1 < cursor.boundaries.size()) {
    const auto start = cursor.boundaries[cursor.batch];
    const auto end = cursor.boundaries[cursor.batch + 1];
    // Delimit each batch for the common file validator. Its output is shared,
    // preserving order checks across a block and a sidecar in different batches.
    std::string files = "{\"files\":[";
    const auto first = text.find_first_not_of(" \t\r\n,", start);
    if (first >= end) return invalid();
    files.append(text, first, end - first);
    files += "]}";
    if (!appendManifestFiles(files, cursor.parsed, cursor.counts).ok) return invalid();
    ++cursor.batch;
    if (pause()) return fail("library_deferred", "");
  }
  if (cursor.parsed.files.size() != cursor.fileCount ||
      !finishManifest(cursor.envelope, cursor.parsed, cursor.fields, cursor.counts).ok)
    return invalid();
  return {true, "ok", ""};
}

InstallStatus MapTransferInstaller::readInstalledMapMetadata(
    const std::string &sessionId, InstalledMap &map, MapManifest &manifest,
    MetadataCursor *progress, const InventoryYield &shouldYield) const {
  // Only an explicit deferral keeps state, including on early marker errors.
  auto cursor = progress ? std::move(progress->pending) : nullptr;
  // Reset in place: an aggregate temporary consumes hundreds of stack bytes
  // with libstdc++ even when the metadata workspace itself lives in PSRAM.
  map.sessionId.clear(); map.mapId.clear(); map.root.clear();
  map.manifestReceipt.clear(); map.signedManifestReceipt.clear();
  map.presentation.displayName.clear(); map.presentation.boundsE7.fill(0);
  map.presentation.hasBoundsE7 = false; map.payloadBytes = 0;
  map.available = true; map.filesChecked = false;
  map.contents = root_state::ContentsState::Settled;
  if (!safeId(sessionId)) return fail("library_identity", "invalid map session");
  // The reader is nested under readCompleteMap. Keep both paths off the
  // worker stack with the rest of the per-call metadata scratch space.
  struct Workspace {
    struct stat entry{}; ReadyStreamMap ready;
    std::string root, path, receipt, signedReceipt, marker;
  };
  const auto workspace = makeActivationWorkspace<Workspace>();
  auto &root = workspace->root;
  root = "/VECTMAP/.maps/";
  root += sessionId;
  workspace->path = joinPath(storageRoot_, root);
  const auto &path = workspace->path;
  auto &entry = workspace->entry;
#if defined(ARDUINO)
  // ESP-IDF's FAT VFS has no symlinks and does not provide lstat.
  const int inspected = ::stat(path.c_str(), &entry);
#else
  const int inspected = ::lstat(path.c_str(), &entry);
#endif
  if (inspected != 0 || !S_ISDIR(entry.st_mode))
    return fail("library_missing", "installed map is missing");
  // Prepared/uncommitted content must never become selectable through the
  // library, even if it shares a session with a previously consumed stream.
  auto rootState = rootMarkers(path);
  if (rootState.has(root_state::Marker::OperationPrepared))
    return fail("library_uncommitted", "map installation is not complete");
  const bool stream = rootState.uploadFinished();
  auto &ready = workspace->ready;
  // Selection and active-map readers use the primary manifest. Inventory,
  // verification and removal must bind the same bytes to the ready receipt.
  // Leave .bak to recovery even if it matches a damaged primary's receipt.
  if (!safeActiveRoot(root) || rootState.unusableActiveRoot())
    return fail("library_manifest", "installed map metadata is invalid");
  if (cursor && cursor->stream != stream)
    return fail("library_manifest", "installation changed during verification");
  if (!cursor) {
    cursor = makeActivationWorkspace<MetadataRead>();
    cursor->stream = stream;
  }
  if (auto result = resumeManifestRead(joinPath(path, kInstalledManifestFile),
                                       *cursor, shouldYield); !result.ok) {
    if (progress && result.code == "library_deferred") {
      progress->pending = std::move(cursor);
      return result;
    }
    return fail("library_manifest", "installed map metadata is invalid");
  }
  if (stream && !readStreamMapMetadata(sessionId, ready, false, nullptr, &cursor->digest).ok)
    return fail("library_manifest", "installed map metadata is invalid");
  manifest = std::move(cursor->parsed);
  cursor.reset();
  auto &receipt = workspace->receipt; auto &signedReceipt = workspace->signedReceipt;
  if (stream) {
    if (ready.mapId != manifest.mapId)
      return fail("library_receipt", "installed stream receipt is invalid");
    bool consumed = false;
    for (const auto &suffix : {"", ".bak"}) {
      auto &marker = workspace->marker; marker.clear();
      if (readTextFile(joinPath(path, kStreamConsumedFile) + suffix, marker, 2048) &&
          jsonStringValue(marker, "sessionId") == sessionId &&
          jsonStringValue(marker, "mapId") == ready.mapId &&
          jsonStringValue(marker, "manifestReceipt") == ready.manifestReceipt &&
          jsonStringValue(marker, "signedManifestReceipt") == ready.signedManifestReceipt &&
          jsonStringValue(marker, "operationID") == ready.operationID) consumed = true;
    }
    if (!consumed) return fail("library_uncommitted", "map has no completed installation");
    receipt = ready.manifestReceipt;
    signedReceipt = ready.signedManifestReceipt;
  } else {
    // Existing verified archive installations migrate in place, without a copy.
    receipt = manifestReceipt(manifest);
    auto &stored = workspace->marker;
    if (!readTextFile(joinPath(path, kInstalledReceiptFile), stored, 64) || stored != receipt)
      return fail("library_receipt", "installed archive receipt is invalid");
  }
  map.sessionId = sessionId; map.root = root; map.mapId = manifest.mapId;
  map.manifestReceipt = receipt; map.signedManifestReceipt = signedReceipt;
  map.presentation.displayName = manifest.displayName;
  map.presentation.boundsE7 = manifest.boundsE7;
  map.presentation.hasBoundsE7 = manifest.hasBoundsE7;
  for (const auto &file : manifest.files) map.payloadBytes += file.bytes;
  map.contents = contentsState(root);
  map.available = map.contents != root_state::ContentsState::Damaged;
  return {true, "library_installed", ""};
}

bool MapTransferInstaller::finishInstalledMapAvailability(
    InstalledMap &map, const MapManifest &manifest, size_t &nextFile,
    const InventoryYield &shouldYield) const {
  const auto path = joinPath(storageRoot_, map.root);
  // One missing or truncated file already settles the answer.
  for (; map.available && nextFile < manifest.files.size(); ++nextFile) {
    if (shouldYield && shouldYield())
      return false;
    const auto &file = manifest.files[nextFile];
    uint64_t bytes = 0;
    if (!startsWith(file.publishPath, kVectMapPrefix) ||
        !fileSize(joinPath(path, file.publishPath.substr(std::strlen(kVectMapPrefix))), bytes) ||
        bytes != file.bytes)
      map.available = false;
  }
  map.filesChecked = true;
  return true;
}

InstallStatus MapTransferInstaller::resumeInstalledMapCheck(
    LibraryFileCheck &check, const InventoryYield &shouldYield) const {
  if (!check.opened) {
    if (shouldYield && shouldYield())
      return fail("library_deferred", "");
    const auto metadata =
        readInstalledMapMetadata(check.sessionId, check.map, check.manifest,
                                 &check.metadata, shouldYield);
    if (!metadata.ok)
      return metadata;
    check.nextFile = 0;
    check.opened = true;
  }
  if (!finishInstalledMapAvailability(check.map, check.manifest, check.nextFile,
                                      shouldYield))
    return fail("library_deferred", "");
  return {true, "library_checked", ""};
}

root_state::ContentsState MapTransferInstaller::contentsState(const std::string &root) const {
  const auto path = joinPath(storageRoot_, root);
  if (!rootMarkerPresent(path, root_state::Marker::ContentsCheck))
    return root_state::ContentsState::Settled;
  const auto marker = root_state::markerPath(path, root_state::Marker::ContentsCheck);
  std::string text;
  if (!readTextFile(marker, text, 16) && !fileExists(marker))
    readTextFile(marker + ".bak", text, 16);
  return root_state::parseContentsMarker(text);
}

bool MapTransferInstaller::writeContentsMarker(const std::string &root, const char *text) const {
  return writeTextFileAtomic(root_state::markerPath(joinPath(storageRoot_, root),
                                                    root_state::Marker::ContentsCheck), text);
}

bool MapTransferInstaller::clearContentsMarker(const std::string &root) const {
  const auto path = joinPath(storageRoot_, root);
  if (!rootMarkerPresent(path, root_state::Marker::ContentsCheck)) return true;
  const auto marker = root_state::markerPath(path, root_state::Marker::ContentsCheck);
  // The backup goes first: alone it would stand for an older state.
  return removeTree(marker + ".bak") && removeTree(marker);
}

void MapTransferInstaller::ContentsCheck::park() {
  metadata.pending.reset();
  confirmingReceipt.clear();
  opened = secondRead = false;
  std::vector<File>().swap(files);
  std::string().swap(text);
  offset = 0;
  sha = {};
}

InstallStatus MapTransferInstaller::openContentsCheck(
    ContentsCheck &check, const InventoryYield &shouldYield) const {
  struct Workspace { InstalledMap map; MapManifest manifest; };
  const auto w = makeActivationWorkspace<Workspace>();
  auto status = readInstalledMapMetadata(check.sessionId, w->map, w->manifest,
                                         &check.metadata, shouldYield);
  if (!status.ok) return status;
  if (check.receipt != w->map.manifestReceipt) check.nextFile = 0;
  check.receipt = w->map.manifestReceipt;
  check.root = w->map.root;
  const size_t prefix = std::strlen(kVectMapPrefix);
  size_t characters = 0;
  for (const auto &file : w->manifest.files) {
    if (!startsWith(file.publishPath, kVectMapPrefix))
      return fail("library_manifest", "installed map metadata is invalid");
    characters += file.publishPath.size() - prefix + file.sha256.size() + 2;
  }
  check.files.clear(); check.files.reserve(w->manifest.files.size());
  check.text.clear(); check.text.reserve(characters);
  for (const auto &file : w->manifest.files) {
    check.files.push_back({static_cast<uint32_t>(check.text.size()), file.bytes});
    check.text.append(file.publishPath, prefix, std::string::npos).push_back('\0');
    check.text.append(file.sha256).push_back('\0');
  }
  check.opened = true;
  return status;
}

MapTransferInstaller::FileContents MapTransferInstaller::readFileContents(
    ContentsCheck &check, const InventoryYield &shouldYield) const {
  constexpr size_t kStepBytes = 4096, kHeartbeatBytes = 64U * 1024U;
  const auto &file = check.files[check.nextFile];
  const char *name = check.text.c_str() + file.text;
  const char *digest = name + std::strlen(name) + 1;
  const auto path = joinPath(joinPath(storageRoot_, check.root), name);
  uint64_t bytes = 0;
  if (!fileSize(path, bytes) || bytes != file.bytes) return FileContents::Differs;
  // Opened again for every slice: no file stays open while other work runs.
  MapReadFile input(path);
  if (check.offset != 0) input.seek(static_cast<off_t>(check.offset));
  if (!input) return FileContents::Differs;
  struct Buffer { std::array<char, kStepBytes> bytes; };
  const auto buffer = makeActivationWorkspace<Buffer>();
  size_t sinceHeartbeat = 0;
  while (check.offset < file.bytes) {
    if (shouldYield && shouldYield()) return FileContents::Deferred;
    const auto count = static_cast<size_t>(
        std::min<uint64_t>(kStepBytes, file.bytes - check.offset));
    input.read(buffer->bytes.data(), count);
    if (!input) return FileContents::Differs;
    check.sha.update(reinterpret_cast<const uint8_t *>(buffer->bytes.data()), count);
    check.offset += count;
    sinceHeartbeat += count;
    if (storageProgressCallback_ && sinceHeartbeat >= kHeartbeatBytes) {
      storageProgressCallback_(storageProgressContext_);
      sinceHeartbeat = 0;
    }
  }
  if (storageProgressCallback_) storageProgressCallback_(storageProgressContext_);
  return check.sha.finalHex() == digest ? FileContents::Match : FileContents::Differs;
}

InstallStatus MapTransferInstaller::resumeContentsCheck(
    ContentsCheck &check, const InventoryYield &shouldYield) const {
  do {
    if (!check.opened) {
      if (shouldYield && shouldYield()) return fail("library_deferred", "");
      const auto opened = openContentsCheck(check, shouldYield);
      if (opened.code == "library_deferred") return opened;
      if (!check.confirmingReceipt.empty()) {
        // A repeated mismatch is a verdict only if the same installed map is
        // still readable. This second metadata check must yield as well.
        if (!opened.ok || check.receipt != check.confirmingReceipt) {
          check.park();
          return fail("library_contents_read", "map contents could not be read");
        }
        check.confirmingReceipt.clear();
        (void)writeContentsMarker(check.root, root_state::kContentsDamaged);
        return {true, "library_contents_damaged", ""};
      }
      if (!opened.ok) return opened;
    }
    while (check.nextFile < check.files.size()) {
      // Asks shouldYield once before every read, so each call can get further.
      const auto contents = readFileContents(check, shouldYield);
      if (contents == FileContents::Deferred) return fail("library_deferred", "");
      check.offset = 0;
      check.sha = {};
      if (contents == FileContents::Match) {
        ++check.nextFile;
        check.secondRead = false;
        continue;
      }
      if (!check.secondRead) {
        check.secondRead = true;
        continue;
      }
      check.park();
      check.confirmingReceipt = check.receipt;
      break; // Reopen for confirmation, without nesting another stack frame.
    }
  } while (!check.opened);
  (void)clearContentsMarker(check.root);
  return {true, "library_contents_proven", ""};
}

InstallStatus MapTransferInstaller::readMapLibrary(
    std::vector<InstalledMap> &maps, std::vector<InstalledMap> known) const {
  const auto scan = makeActivationWorkspace<LibraryScan>();
  scan->known = std::move(known);
  auto status = resumeMapLibrary(*scan, nullptr);
  maps = std::move(scan->maps);
  return status;
}

InstallStatus MapTransferInstaller::resumeMapLibrary(
    LibraryScan &scan, const InventoryYield &shouldYield) const {
  if (!scan.opened) {
    const auto root = joinPath(storageRoot_, "/VECTMAP/.maps");
    scan.directory.reset(::opendir(root.c_str()));
    if (!scan.directory && errno != ENOENT)
      return fail("library_read", "could not read map library");
    scan.opened = true;
  }
  while (scan.directory && scan.maps.size() < kMaximumLibraryMaps) {
    if (scan.pendingSession.empty()) {
      errno = 0;
      const auto *entry = ::readdir(scan.directory.get());
      if (entry == nullptr) {
        if (errno != 0)
          return fail("library_read", "could not read map library");
        break;
      }
      if (!safeId(entry->d_name))
        continue;
      const auto known = std::find_if(scan.known.begin(), scan.known.end(),
          [&](const InstalledMap &map) { return map.sessionId == entry->d_name; });
      if (known != scan.known.end()) {
        scan.maps.push_back(*known);
        continue;
      }
      scan.pendingSession = entry->d_name;
    }
    // Only a map without known metadata costs card reads worth a pause.
    if (shouldYield && shouldYield())
      return fail("library_deferred", "");
    scan.maps.emplace_back();
    const auto metadata = readInstalledMapMetadata(
        scan.pendingSession, scan.maps.back(), scan.manifest, &scan.metadata, shouldYield);
    if (!metadata.ok) scan.maps.pop_back();
    if (metadata.code == "library_deferred") return metadata;
    // The summary owns everything the inventory needs. Free this file list
    // before allocating the next map's resumable parsing workspace.
    scan.manifest = {};
    scan.pendingSession.clear();
    if (storageProgressCallback_) storageProgressCallback_(storageProgressContext_);
  }
  scan.directory.reset();
  std::sort(scan.maps.begin(), scan.maps.end(), [](const InstalledMap &a, const InstalledMap &b) {
    return a.sessionId < b.sessionId;
  });
  return {true, "ok", ""};
}

bool InstalledMap::sameInstallation(const InstalledMap &other) const {
  return sessionId == other.sessionId && mapId == other.mapId && root == other.root &&
      manifestReceipt == other.manifestReceipt &&
      signedManifestReceipt == other.signedManifestReceipt &&
      payloadBytes == other.payloadBytes &&
      presentation.displayName == other.presentation.displayName &&
      presentation.hasBoundsE7 == other.presentation.hasBoundsE7 &&
      presentation.boundsE7 == other.presentation.boundsE7;
}

// One JSON object per line behind a header that authenticates the rest, so a
// damaged or foreign file reads as no index at all.
bool MapTransferInstaller::writeLibraryIndex(const std::vector<InstalledMap> &maps) const {
  std::string body;
  for (const auto &map : maps) {
    body += "{\"sessionId\":\"" + jsonEscape(map.sessionId) + "\",\"mapId\":\"" +
        jsonEscape(map.mapId) + "\",\"manifestReceipt\":\"" + map.manifestReceipt +
        "\",\"signedManifestReceipt\":\"" + map.signedManifestReceipt +
        "\",\"payloadBytes\":" + std::to_string(map.payloadBytes);
    if (map.presentation.hasBoundsE7) {
      const auto &b = map.presentation.boundsE7;
      body += ",\"boundsE7\":[" + std::to_string(b[0]) + "," + std::to_string(b[1]) +
          "," + std::to_string(b[2]) + "," + std::to_string(b[3]) + "]";
    }
    body += ",\"displayName\":\"" + jsonEscape(map.presentation.displayName) + "\"}\n";
  }
  const auto digest = sha256Hex(reinterpret_cast<const uint8_t *>(body.data()), body.size());
  return mkdirs(joinPath(storageRoot_, "/VECTMAP")) &&
      writeTextFileAtomic(joinPath(storageRoot_, kLibraryIndexFile),
          "{\"schemaVersion\":1,\"sha256\":\"" + digest + "\"}\n" + body);
}

bool MapTransferInstaller::readLibraryIndex(std::vector<InstalledMap> &maps) const {
  maps.clear();
  const auto path = joinPath(storageRoot_, kLibraryIndexFile);
  std::string text;
  if (!readTextFile(path, text, kMaxLibraryIndexBytes)) return false;
  size_t cursor = text.find('\n');
  if (cursor == std::string::npos) return false;
  const auto header = text.substr(0, cursor++);
  if (jsonUintValue(header, "schemaVersion") != 1 ||
      jsonStringValue(header, "sha256") !=
          sha256Hex(reinterpret_cast<const uint8_t *>(text.data()) + cursor, text.size() - cursor))
    return false;
  while (cursor < text.size()) {
    const size_t end = text.find('\n', cursor);
    if (end == std::string::npos || maps.size() == kMaximumLibraryMaps) {
      maps.clear();
      return false;
    }
    const auto line = text.substr(cursor, end - cursor);
    cursor = end + 1;
    maps.emplace_back();
    auto &map = maps.back();
    map.sessionId = jsonStringValue(line, "sessionId");
    map.mapId = jsonStringValue(line, "mapId");
    map.root = std::string("/VECTMAP/.maps/") + map.sessionId;
    map.manifestReceipt = jsonStringValue(line, "manifestReceipt");
    map.signedManifestReceipt = jsonStringValue(line, "signedManifestReceipt");
    map.payloadBytes = jsonUintValue(line, "payloadBytes");
    map.presentation.displayName = jsonPresentationStringValue(line, "displayName");
    map.presentation.hasBoundsE7 = jsonPresentationBoundsE7(line, map.presentation.boundsE7);
    if (!map.presentation.hasBoundsE7) map.presentation.boundsE7.fill(0);
    if (!safeId(map.sessionId) || map.mapId.empty() || !isHexSha256(map.manifestReceipt) ||
        (!map.signedManifestReceipt.empty() && !isHexSha256(map.signedManifestReceipt))) {
      maps.clear();
      return false;
    }
  }
  return true;
}

bool MapTransferInstaller::installedMapCovers(const InstalledMap &map,
    int32_t latitudeE7, int32_t longitudeE7) const {
  return map.available && map.contains(latitudeE7, longitudeE7) && mapRootHasBlock(map.root, latitudeE7, longitudeE7);
}

uint64_t libraryPositionBlockKey(int32_t latitudeE7, int32_t longitudeE7) {
  latitudeE7 = std::max<int32_t>(-850511287, std::min<int32_t>(850511287, latitudeE7));
  longitudeE7 = std::max<int32_t>(-1800000000, std::min<int32_t>(1800000000, longitudeE7));
  constexpr double radius = 6378137.0, radians = 0.017453292519943295;
  const auto x = static_cast<int32_t>((longitudeE7 / 10000000.0) * radians * radius);
  const auto y = static_cast<int32_t>(std::log(std::tan(
      (latitudeE7 / 10000000.0) * radians / 2.0 + 0.7853981633974483)) * radius);
  return (uint64_t(uint32_t(x >> 12)) << 32) | uint32_t(y >> 12);
}

bool MapTransferInstaller::mapRootHasBlock(const std::string &root,
    int32_t latitudeE7, int32_t longitudeE7) const {
  if (!safeActiveRoot(root) || latitudeE7 < -850511287 || latitudeE7 > 850511287 ||
      longitudeE7 < -1800000000 || longitudeE7 > 1800000000) return false;
  // Match the renderer's Web Mercator / 4096-meter block / 16-block folder
  // addressing. Bounds alone overstate coverage for route corridors and holes.
  constexpr double radius = 6378137.0, radians = 0.017453292519943295;
  const auto x = static_cast<int32_t>((longitudeE7 / 10000000.0) * radians * radius);
  const auto y = static_cast<int32_t>(std::log(std::tan(
      (latitudeE7 / 10000000.0) * radians / 2.0 + 0.7853981633974483)) * radius);
  char relative[64]{};
  std::snprintf(relative, sizeof(relative), "/%+04d%+04d/%d_%d",
      int(x >> 16), int(y >> 16), int((x >> 12) & 15), int((y >> 12) & 15));
  const auto base = joinPath(storageRoot_, root) + relative;
  return fileExists(base + ".fmb") || fileExists(base + ".fmp");
}

// The map that a damaged one would give way to. Its own contents may still be
// unread: then the check goes on with it once it is selected again.
bool MapTransferInstaller::canReturnTo(const ActiveMapSelection &selection) const {
  return !selection.sessionId.empty() &&
      selection.root == std::string("/VECTMAP/.maps/") + selection.sessionId &&
      rollbackRootMatches(selection.root, selection.mapId, selection.manifestReceipt,
                          selection.signedManifestReceipt) &&
      contentsState(selection.root) != root_state::ContentsState::Damaged;
}

// What the card says about a map that is about to be selected: nothing when its
// contents are proven, otherwise that the full read is still owed.
InstallStatus MapTransferInstaller::recordContentsCheck(const InstalledMap &map,
                                                        bool contentsProven) const {
  if (contentsProven ? clearContentsMarker(map.root)
                     : map.contents == root_state::ContentsState::Pending ||
                           writeContentsMarker(map.root, root_state::kContentsPending))
    return {true, "recorded", ""};
  noteStorageWriteFailure("contents_marker", 0);
  return fail("library_selection", "map selection could not be recorded");
}

// Recovery, contents verification and pointer reconciliation can each parse
// another manifest. Keep only the metadata needed to switch after this read.
InstallStatus MapTransferInstaller::readSelectionTarget(
    const std::string &sessionId, InstalledMap &map, MapTargetMetadata &target) const {
  const auto manifest = makeActivationWorkspace<MapManifest>();
  auto status = readCompleteMap(sessionId, map, *manifest);
  if (status.ok)
    fillTargetMetadata(*manifest, target);
  return status;
}

InstallStatus MapTransferInstaller::selectInstalledMap(
    const std::string &sessionId, const std::string &receipt, bool contentsProven,
    ActiveMapSelection *selected) const {
  if (hasInterruptedActivation()) return fail("library_busy", "map activation needs recovery");
  struct Workspace { InstalledMap map; ActiveMapSelection previous; MapTargetMetadata target; };
  const auto w = makeActivationWorkspace<Workspace>();
  auto status = readSelectionTarget(sessionId, w->map, w->target);
  if (!status.ok) return status;
  if (receipt != w->map.manifestReceipt) return fail("library_identity", "map version changed");
  status = readActiveMap(w->previous);
  if (status.code == "active_read" || status.code == "active_invalid") {
    const auto recovered = recoverActiveSelection();
    if (!recovered.ok) return recovered;
    status = readActiveMap(w->previous);
  }
  if (!status.ok && status.code != "active_missing") return status;
  if (w->previous.root == w->map.root) {
    if (selected) *selected = std::move(w->previous);
    return {true, "selected", ""};
  }
  if (!contentsProven && !canReturnTo(w->previous)) {
    // Damage found later would leave the rider with this map: the selected map
    // can neither be removed nor installed again.
    const auto check = makeActivationWorkspace<ContentsCheck>();
    check->sessionId = sessionId;
    status = resumeContentsCheck(*check, nullptr);
    if (!status.ok) return status;
    if (status.code != "library_contents_proven")
      return fail("library_integrity", "installed map checksum does not match");
    contentsProven = true;
  }
  // Before the pointer moves, so that no power cut can lose what is owed.
  status = recordContentsCheck(w->map, contentsProven);
  if (!status.ok) return status;
  status = switchToInstalledMap(w->map, std::move(w->target), w->previous);
  if (status.ok && selected) *selected = std::move(w->previous);
  return status;
}

InstallStatus MapTransferInstaller::leaveDamagedMap(
    const std::string &sessionId, ActiveMapSelection &shown) const {
  if (hasInterruptedActivation()) return fail("library_busy", "map activation needs recovery");
  auto status = readActiveMap(shown);
  if (!status.ok) return status;
  // An earlier attempt moved the pointer but could not report it.
  if (shown.sessionId != sessionId) return {true, "selected", ""};
  struct Workspace { InstalledMap map; ActiveMapSelection target; MapTargetMetadata metadata; };
  const auto w = makeActivationWorkspace<Workspace>();
  auto &target = w->target;
  target.mapId = shown.previousMapId; target.sessionId = shown.previousSessionId;
  target.root = shown.previousRoot; target.target = shown.previousTarget;
  target.manifestReceipt = shown.previousManifestReceipt;
  target.signedManifestReceipt = shown.previousSignedManifestReceipt;
  if (!canReturnTo(target) || !readSelectionTarget(target.sessionId, w->map, w->metadata).ok ||
      w->map.mapId != target.mapId)
    return fail("library_no_fallback", "no intact map to go back to");
  status = recordContentsCheck(w->map, false);
  if (!status.ok) return status;
  // The damaged map becomes the previous one. If the renderer refuses the
  // other map, its rollback names what is still on screen.
  return switchToInstalledMap(w->map, std::move(w->metadata), shown);
}

InstallStatus MapTransferInstaller::switchToInstalledMap(
    const InstalledMap &map, MapTargetMetadata &&target,
    ActiveMapSelection &selection) const {
  struct Workspace { ActiveMapSelection next, actual; };
  const auto w = makeActivationWorkspace<Workspace>();
  auto &next = w->next;
  next.mapId = map.mapId; next.sessionId = map.sessionId; next.root = map.root;
  next.target = std::move(target);
  if (!map.signedManifestReceipt.empty()) {
    next.manifestReceipt = map.manifestReceipt; next.signedManifestReceipt = map.signedManifestReceipt;
  }
  if (!selection.root.empty()) {
    const auto &previous = selection;
    next.previousMapId = previous.mapId; next.previousSessionId = previous.sessionId;
    next.previousRoot = previous.root; next.previousTarget = previous.target;
    next.previousManifestReceipt = previous.manifestReceipt;
    next.previousSignedManifestReceipt = previous.signedManifestReceipt;
  }
  // Reuse the canonical selection's readback, atomic backup and predecessor
  // anchors. There is no file move and no new upload/installation receipt.
  if (writeActiveMap(next)) {
    selection = std::move(next);
    return {true, "selected", ""};
  }
  // A failed readback is ambiguous: reconcile the canonical pointer before
  // reporting failure, so a completed write cannot strand the old renderer.
  const auto recovered = recoverActiveSelection();
  if (!recovered.ok) return recovered;
  auto &actual = w->actual;
  const auto actualStatus = readActiveMap(actual);
  if (actualStatus.code == "active_read") return actualStatus;
  if (actualStatus.ok && actual.root == next.root && actual.mapId == next.mapId &&
      actual.manifestReceipt == next.manifestReceipt && actual.signedManifestReceipt == next.signedManifestReceipt) {
    selection = std::move(actual);
    return {true, "selected", ""};
  }
  return fail("library_selection", "map selection did not complete");
}

InstallStatus MapTransferInstaller::removeInstalledMap(
    const std::string &sessionId, const std::string &receipt,
    const std::string &shownRoot) const {
  if (hasInterruptedActivation()) return fail("library_busy", "map activation needs recovery");
  // Removal needs the exact identity, not the payload: a damaged map goes too.
  InstalledMap map;
  auto status = readInstalledMapMetadata(sessionId, map, *makeActivationWorkspace<MapManifest>());
  if (!status.ok) return status;
  if (receipt != map.manifestReceipt) return fail("library_identity", "map version changed");
  ActiveMapSelection selected; status = readActiveMap(selected);
  if (!status.ok && status.code != "active_missing") return status;
  if (map.root == selected.root) return fail("library_in_use", "map is selected");
  if (map.root == selected.previousRoot || selectionAnchorProtectsRoot(map.root)) {
    if (selected.root.empty()) {
      // Nothing is selected, so recovery found no usable record. A damaged map
      // backs nothing up; a good one is what the rider would select next.
      const auto own = makeActivationWorkspace<ActiveMapSelection>();
      own->root = map.root; own->mapId = map.mapId;
      own->manifestReceipt = map.manifestReceipt;
      own->signedManifestReceipt = map.signedManifestReceipt;
      const auto check = checkAnchorSelection(*own);
      if (check == RootCheck::Ready) {
        clearSustainedReadFailure(ReadFailureKind::AnchorTarget, map.root);
        return fail("library_in_use", "map is retained until a map is selected");
      }
      if (check == RootCheck::IoError &&
          !noteSustainedReadFailure(ReadFailureKind::AnchorTarget, map.root,
                                    lastReadError))
        return fail("library_in_use", "map is retained until a map is selected");
    } else if (selected.root != shownRoot) {
      return fail("library_in_use", "map is retained until the selected map is shown");
    }
    status = releaseRetainedMap(map.root);
    if (!status.ok) return status;
  }
  const auto source = joinPath(storageRoot_, map.root);
  const auto tombstone = joinPath(storageRoot_, "/VECTMAP/.maps/.removing-" + sessionId);
  if (!removeTree(tombstone) || renameStoragePath(source.c_str(), tombstone.c_str()) != 0)
    return fail("library_remove", "could not stage installed map removal");
  // A power cut during recursive deletion leaves only a recognizable tombstone.
  // Boot/refresh pruning reclaims it, even after the manifest has been deleted.
  removeTree(tombstone);
  return {true, "library_removed", ""};
}

bool MapTransferInstaller::automaticMapSelection() const {
  std::string value;
  const auto path = joinPath(storageRoot_, "/VECTMAP/.library-automatic");
  auto read = readBoundedText(path, value, 8);
  if (read == TextRead::Missing) read = readBoundedText(path + ".bak", value, 8);
  return read == TextRead::Missing || (read == TextRead::Complete && value == "auto\n");
}

bool MapTransferInstaller::setAutomaticMapSelection(bool enabled) const {
  return mkdirs(joinPath(storageRoot_, "/VECTMAP")) &&
      writeTextFileAtomic(joinPath(storageRoot_, "/VECTMAP/.library-automatic"),
                             enabled ? "auto\n" : "manual\n");
}

bool MapTransferInstaller::writeManualSelectionIntent(const std::string &sessionId,
    const std::string &root, const std::string &receipt) const {
  if (!safeId(sessionId) || !safeActiveRoot(root) || !isHexSha256(receipt)) return false;
  return mkdirs(joinPath(storageRoot_, "/VECTMAP")) &&
      writeTextFileAtomic(joinPath(storageRoot_, kManualSelectionIntentFile),
          "{\"manifestReceipt\":\"" + receipt + "\",\"root\":\"" + root +
          "\",\"sessionId\":\"" + sessionId + "\"}\n");
}

bool MapTransferInstaller::manualSelectionIntentPending() const {
  const auto path = joinPath(storageRoot_, kManualSelectionIntentFile);
  return !selectionFileMissing(path) || !selectionFileMissing(path + ".bak");
}

bool MapTransferInstaller::discardManualSelectionIntent() const {
  const auto path = joinPath(storageRoot_, kManualSelectionIntentFile);
  return removeTree(path) && removeTree(path + ".bak") && removeTree(path + ".tmp");
}

InstallStatus MapTransferInstaller::reconcileManualSelectionIntent() const {
  const auto path = joinPath(storageRoot_, kManualSelectionIntentFile);
  const auto validIntent = [&](const std::string &text) {
    return safeId(jsonStringValue(text, "sessionId")) &&
           safeActiveRoot(jsonStringValue(text, "root")) &&
           isHexSha256(jsonStringValue(text, "manifestReceipt"));
  };
  std::string intent;
  auto read = readBoundedText(path, intent, 1024);
  if (read == TextRead::Missing || read == TextRead::Oversized ||
      (read == TextRead::Complete && !validIntent(intent))) {
    std::string backupText;
    const auto backup = readBoundedText(path + ".bak", backupText, 1024);
    if (read == TextRead::Missing && backup == TextRead::Missing)
      return {true, "library_intent_none", ""};
    if (backup == TextRead::Error)
      return fail("library_policy_write", "manual selection journal must be retried");
    if (backup == TextRead::Complete && validIntent(backupText)) {
      intent = std::move(backupText);
      read = TextRead::Complete;
    } else {
      read = TextRead::Oversized;
    }
  }
  if (read == TextRead::Error)
    return fail("library_policy_write", "manual selection journal must be retried");
  if (hasInterruptedActivation())
    return fail("library_policy_write", "manual selection awaits activation recovery");
  ActiveMapSelection active;
  const auto status = readActiveMap(active);
  if (status.code == "active_read")
    return fail("library_policy_write", "manual selection must be retried");
  // The canonical pointer is still under recovery: keep the journal so the
  // manual pin is neither lost nor applied to a pointer that may roll back.
  if (!status.ok && status.code != "active_missing") return status;
  if (status.code == "active_missing") {
    const std::string activeBackup = joinPath(storageRoot_, kActiveMapFile) + ".bak";
    if (!selectionFileMissing(activeBackup))
      return fail("library_policy_write", "manual selection awaits active pointer recovery");
    for (unsigned slot = 0; slot < 2; ++slot) {
      const auto anchorPath =
          joinPath(storageRoot_, "/VECTMAP/.selection-anchor-" + std::to_string(slot));
      std::string bytes;
      const auto anchorRead =
          readBoundedText(anchorPath, bytes, selection_anchor::kMaximumBytes);
      if (anchorRead == TextRead::Missing) continue;
      if (anchorRead != TextRead::Complete)
        return fail("library_policy_write", "manual selection awaits anchor recovery");
      selection_anchor::Record record;
      const auto decoded = selection_anchor::decode(bytes, record);
      if (decoded == selection_anchor::Decode::Unsupported)
        return fail("library_policy_write", "manual selection awaits anchor recovery");
      if (decoded != selection_anchor::Decode::Valid) continue;
      if (!record.device.empty() && record.device != operationDeviceID_) continue;
      const auto anchored = makeActivationWorkspace<ActiveMapSelection>();
      if (read == TextRead::Complete &&
          parseActiveMapText(record.selection, *anchored).ok &&
          anchored->sessionId == jsonStringValue(intent, "sessionId") &&
          anchored->root == jsonStringValue(intent, "root") &&
          (anchored->manifestReceipt.empty() ||
           anchored->manifestReceipt == jsonStringValue(intent, "manifestReceipt"))) {
        const auto check = checkAnchorSelection(*anchored);
        if (check == RootCheck::Ready || check == RootCheck::IoError)
          return fail("library_policy_write", "manual selection awaits anchor recovery");
      }
    }
  }
  // The pointer is the durable outcome of Use. Only the journaled exact target
  // pins manual selection; any other pointer means Use never took effect or
  // was rolled back, so the earlier automatic/manual policy stays unchanged.
  const bool selected = read == TextRead::Complete && status.ok &&
      active.sessionId == jsonStringValue(intent, "sessionId") &&
      active.root == jsonStringValue(intent, "root") &&
      (active.manifestReceipt.empty() ||
       active.manifestReceipt == jsonStringValue(intent, "manifestReceipt"));
  if (selected && !setAutomaticMapSelection(false))
    return fail("library_policy_write", "manual map selection must persist");
  if (!discardManualSelectionIntent())
    return fail("library_intent_cleanup", "manual selection journal cleanup must retry");
  return {true, selected ? "library_intent_manual" : "library_intent_discarded", ""};
}

bool MapTransferInstaller::pruneObsoleteInstalledMaps(
    const std::string &keepInstallingSessionId, InventoryYield shouldYield) const {
  if (!keepInstallingSessionId.empty() && !safeId(keepInstallingSessionId))
    return false;
  ActiveMapSelection selected;
  InstallStatus status = readActiveMap(selected);
  if (!status.ok && status.code != "active_missing")
    return false;
  if (status.code == "active_missing" &&
      !selectionFileMissing(joinPath(storageRoot_, kActiveMapFile) + ".bak"))
    return false;
  const bool preserveUnverifiedRoots =
      status.code == "active_missing" && hasQuarantinedActivePointer();
  const std::string root = joinPath(storageRoot_, "VECTMAP/.maps");
  std::string pendingRoot;
  std::string pending;
  const std::string pendingPath =
      joinPath(storageRoot_, kPendingStreamActivationFile);
  if (readTextFile(pendingPath, pending, 2048) ||
      readTextFile(pendingPath + ".bak", pending, 2048)) {
    const std::string candidate = jsonStringValue(pending, "root");
    if (safeActiveRoot(candidate))
      pendingRoot = candidate;
  }
  std::string transactionRoot;
  std::string transactionPreviousRoot;
  std::string transaction;
  if (readTextFile(joinPath(storageRoot_, kActivationTransactionFile),
                   transaction, kActivationTransactionBytes)) {
    const std::string candidate = jsonStringValue(transaction, "root");
    const std::string previousCandidate =
        jsonStringValue(transaction, "previousRoot");
    if (safeActiveRoot(candidate))
      transactionRoot = candidate;
    if (safeActiveRoot(previousCandidate))
      transactionPreviousRoot = previousCandidate;
  }
  DIR *dir = ::opendir(root.c_str());
  if (!dir)
    return errno == ENOENT;
  bool ok = true;
  struct dirent *entry = nullptr;
  while ((entry = ::readdir(dir)) != nullptr) {
    if (shouldYield && shouldYield()) {
      ::closedir(dir);
      return false;
    }
    const std::string name = entry->d_name;
    if (name == "." || name == "..")
      continue;
    if (startsWith(name, ".removing-") && safeId(name.substr(10))) {
      if (!removeTree(joinPath(root, name))) ok = false;
      continue;
    }
    const std::string candidate = std::string("/VECTMAP/.maps/") + name;
    const std::string candidatePath = joinPath(root, name);
    // Keep a single view of each marker. A second failed lookup must never
    // turn a known library map into apparently abandoned staging.
    bool uncertain = false;
    auto rootState = root_state::markers([&](const std::string &path) {
      const auto probe = probePath(path, false);
      if (probe == PathProbe::IoError || probe == PathProbe::WrongType)
        uncertain = true;
      return probe == PathProbe::Present;
    }, candidatePath);
    const auto receipt = probePath(joinPath(candidatePath, kInstalledReceiptFile), false);
    if (receipt != PathProbe::Missing)
      continue;
    const bool keepInstalling = keepInstallingSessionId.empty() ||
                                name == keepInstallingSessionId;
    if (rootState.pruneKeepsByMarkers(keepInstalling) || uncertain)
      continue;
    const bool finished = rootState.uploadFinished();
    const bool prepared = rootState.has(root_state::Marker::OperationPrepared);
    const bool installing = rootState.has(root_state::Marker::Installing);
    if (uncertain)
      continue;
    if (finished) {
      ReadyStreamMap recoverableReady;
      const auto ready = readReadyStreamMap(name, recoverableReady);
      if (ready.ok || ready.code == "stream_ready_read")
        continue;
    }
    const bool explicitlyAbandonedStaging = installing && !finished && !prepared;
    if (candidate == selected.root || candidate == selected.previousRoot ||
        candidate == pendingRoot || candidate == transactionRoot ||
        candidate == transactionPreviousRoot || selectionAnchorProtectsRoot(candidate) ||
        (preserveUnverifiedRoots && !explicitlyAbandonedStaging)) {
      continue;
    }
    // Only delete directories that belong to our map-session namespace.
    // Foreign filesystem metadata must not make map installation fail.
    if (!safeId(name))
      continue;
    if (!removeTree(candidatePath))
      ok = false;
  }
  ::closedir(dir);
  // The original inline /VECTMAP layout is migration evidence, not staging.
  // Preserve it; library installation must never erase an older SD layout.
  return ok;
}

bool MapTransferInstaller::markPendingArchiveActivation(
    const std::string &sessionId) const {
  if (!safeId(sessionId))
    return false;
  const std::string path =
      joinPath(storageRoot_, kPendingArchiveActivationFile);
  return mkdirs(dirnameOf(path)) && writeTextFileAtomic(path, sessionId);
}

bool MapTransferInstaller::readPendingArchiveActivation(
    std::string &sessionId) const {
  const std::string path =
      joinPath(storageRoot_, kPendingArchiveActivationFile);
  std::string value;
  if (!readTextFile(path, value, 80) || !safeId(value))
    return false;
  sessionId = value;
  return true;
}

bool MapTransferInstaller::clearPendingArchiveActivation() const {
  const std::string path =
      joinPath(storageRoot_, kPendingArchiveActivationFile);
  return removeTree(path) && removeTree(path + ".bak") &&
         removeTree(path + ".tmp");
}

bool MapTransferInstaller::discardStagedSession(
    const std::string &sessionId) const {
  return safeId(sessionId) && removeTree(stagingRoot(sessionId));
}

std::string
MapTransferInstaller::stagingRoot(const std::string &sessionId) const {
  return joinPath(joinPath(storageRoot_, "VECTMAP/.staging"), sessionId);
}

std::string
MapTransferInstaller::stagedArchivePath(const std::string &sessionId) const {
  return joinPath(stagingRoot(sessionId), "pack.zip");
}

InstallStatus MapTransferInstaller::fail(const char *code,
                                         std::string message) const {
  return {false, code, std::move(message)};
}

InstallStatus MapTransferInstaller::fail(const char *code,
                                         const char *message) const {
  return {false, code, message};
}

bool MapTransferInstaller::safeId(const std::string &value) const {
  if (value.empty() || value.size() > 80 || value[0] == '.')
    return false;
  for (char c : value) {
    if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
          (c >= '0' && c <= '9') || c == '-' || c == '_' || c == '.')) {
      return false;
    }
  }
  return value.find("..") == std::string::npos;
}

bool MapTransferInstaller::safeMapId(const std::string &value) const {
  if (value.empty() || value.size() > 64 || value == "." || value == "..")
    return false;
  for (char c : value) {
    if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
          (c >= '0' && c <= '9') || c == '-' || c == '_' || c == '.')) {
      return false;
    }
  }
  return true;
}

bool MapTransferInstaller::safeActiveRoot(const std::string &value) const {
  if (value == "/VECTMAP")
    return true;
  const std::string prefix = "/VECTMAP/.maps/";
  return startsWith(value, prefix) && safeId(value.substr(prefix.size())) &&
         value.find('/', prefix.size()) == std::string::npos;
}

bool MapTransferInstaller::safeRelativePath(const std::string &path) const {
  if (path.empty() || path[0] == '/' || path.size() > 240 ||
      path.find('\\') != std::string::npos ||
      path.find("//") != std::string::npos)
    return false;
  for (size_t start = 0; start < path.size();) {
    const size_t slash = path.find('/', start);
    const size_t end = slash == std::string::npos ? path.size() : slash;
    const size_t length = end - start;
    if (length == 0 || (length == 1 && path[start] == '.') ||
        (length == 2 && path[start] == '.' && path[start + 1] == '.'))
      return false;
    start = end + 1;
  }
  return path.find("..") == std::string::npos;
}

bool MapTransferInstaller::mkdirs(const std::string &path) const {
  if (path.empty())
    return false;
  std::string current;
  size_t i = 0;
  if (path[0] == '/') {
    current = "/";
    i = 1;
  }
  while (i <= path.size()) {
    size_t slash = path.find('/', i);
    std::string part =
        path.substr(i, slash == std::string::npos ? slash : slash - i);
    if (!part.empty()) {
      if (current.size() > 1)
        current += "/";
      current += part;
      if (::mkdir(current.c_str(), 0755) != 0 && errno != EEXIST)
        return false;
    }
    if (slash == std::string::npos)
      break;
    i = slash + 1;
  }
  return true;
}

bool MapTransferInstaller::copyFile(const std::string &from,
                                    const std::string &to) const {
  FileHandle input(from.c_str(), O_RDONLY);
  if (!input) return false;
  FileHandle output(to.c_str(), O_WRONLY | O_CREAT | O_TRUNC);
  if (!output) return false;
  std::array<char, 4096> buffer = {};
  ssize_t count = 0;
  while ((count = descriptor_file::readSome(input.get(), buffer.data(), buffer.size())) > 0) {
    if (!descriptor_file::writeAll(output.get(), buffer.data(), static_cast<size_t>(count))) return false;
  }
  if (count < 0) return false;
  return output.close() == 0;
}

bool MapTransferInstaller::copyTree(const std::string &from,
                                    const std::string &to) const {
  struct stat st;
  if (statStoragePath(from.c_str(), &st) != 0)
    return false;
  if (!S_ISDIR(st.st_mode))
    return copyFile(from, to);
  if (!mkdirs(to))
    return false;
  DIR *dir = ::opendir(from.c_str());
  if (!dir)
    return false;
  struct dirent *entry = nullptr;
  while ((entry = ::readdir(dir)) != nullptr) {
    std::string name = entry->d_name;
    if (name == "." || name == "..")
      continue;
    if (!copyTree(joinPath(from, name), joinPath(to, name))) {
      ::closedir(dir);
      return false;
    }
  }
  ::closedir(dir);
  return true;
}

bool MapTransferInstaller::movePath(const std::string &from,
                                    const std::string &to) const {
  if (!mkdirs(dirnameOf(to)))
    return false;
  if (renameStoragePath(from.c_str(), to.c_str()) == 0)
    return true;
  if (!copyTree(from, to))
    return false;
  return removeTree(from);
}

int MapTransferInstaller::statStoragePath(const char *path, struct stat *info) const {
  return ::stat(path, info);
}

int MapTransferInstaller::renameStoragePath(const char *from, const char *to) const {
  storageMutationBoundary("rename", to, false);
  const int result = ::rename(from, to);
  storageMutationBoundary("rename", to, true);
  return result;
}

bool MapTransferInstaller::removeTree(const std::string &path) const {
  const std::string mapsPrefix = joinPath(storageRoot_, "/VECTMAP/.maps/");
  if (startsWith(path, mapsPrefix) && path.find('/', mapsPrefix.size()) == std::string::npos &&
      selectionAnchorProtectsRoot(path.substr(storageRoot_.size()))) return false;
  struct stat st;
  if (statStoragePath(path.c_str(), &st) != 0)
    return errno == ENOENT;
  if (!S_ISDIR(st.st_mode)) {
    storageMutationBoundary("unlink", path, false);
    const bool removed = ::unlink(path.c_str()) == 0;
    storageMutationBoundary("unlink", path, true);
    return removed;
  }
  DIR *dir = ::opendir(path.c_str());
  if (!dir)
    return false;
  struct dirent *entry = nullptr;
  while ((entry = ::readdir(dir)) != nullptr) {
    std::string name = entry->d_name;
    if (name == "." || name == "..")
      continue;
    if (!removeTree(joinPath(path, name))) {
      ::closedir(dir);
      return false;
    }
  }
  ::closedir(dir);
  storageMutationBoundary("rmdir", path, false);
  const bool removed = ::rmdir(path.c_str()) == 0;
  storageMutationBoundary("rmdir", path, true);
  return removed;
}

std::string
MapTransferInstaller::verificationPath(const std::string &sessionId,
                                       const ManifestFile &file) const {
  const std::string key = sha256Hex(
      reinterpret_cast<const uint8_t *>(file.path.data()), file.path.size());
  return joinPath(joinPath(stagingRoot(sessionId), ".verified"),
                  key + ".sha256");
}

bool MapTransferInstaller::publishStagedFiles(
    const std::string &sessionId, const MapManifest &manifest,
    const std::string &destinationRoot,
    const ActivationProgressCallback &onProgress) const {
  const std::string sourcePrefix =
      std::string(kVectMapPrefix) + manifest.mapId + "/";
  if (!mkdirs(destinationRoot))
    return false;
  uint64_t completed = 0;
  for (const ManifestFile &file : manifest.files) {
    if (!startsWith(file.path, sourcePrefix))
      return false;
    const std::string relative = file.path.substr(sourcePrefix.size());
    const std::string source = joinPath(stagingRoot(sessionId), file.path);
    const std::string destination = joinPath(destinationRoot, relative);
    if (!movePath(source, destination))
      return false;
    completed++;
    if (onProgress)
      onProgress({4, 5, completed, manifest.files.size()});
  }
  return true;
}

bool MapTransferInstaller::publishInstalledMetadata(
    const std::string &sessionId, const MapManifest &manifest,
    const std::string &destinationRoot) const {
  std::string manifestText;
  if (!readTextFile(joinPath(stagingRoot(sessionId), "manifest.json"),
                    manifestText, kMaxManifestBytes)) {
    return false;
  }
  return writeTextFileAtomic(joinPath(destinationRoot, kInstalledManifestFile),
                             manifestText) &&
         writeTextFileAtomic(joinPath(destinationRoot, kInstalledReceiptFile),
                             manifestReceipt(manifest));
}

// Receipt fields are newline-terminated. In-place appends avoid one string
// temporary per operator+ without changing the hashed bytes.
static void appendReceiptLine(std::string &value, const char *text) {
  value += text;
  value += '\n';
}

static void appendReceiptLine(std::string &value, const std::string &text) {
  value += text;
  value += '\n';
}

static void appendReceiptNumber(std::string &value, uint64_t number) {
  value += std::to_string(number);
  value += '\n';
}

std::string
MapTransferInstaller::manifestReceipt(const MapManifest &manifest) const {
  std::string value;
  appendReceiptNumber(value, manifest.schemaVersion);
  appendReceiptLine(value, manifest.mapId);
  appendReceiptLine(value, manifest.renderer);
  appendReceiptNumber(value, manifest.formatVersion);
  appendReceiptNumber(value, manifest.labelProfileVersion);
  for (const std::string &language : manifest.labelLanguages)
    appendReceiptLine(value, language);
  appendReceiptLine(value, manifest.internationalFallback);
  appendReceiptNumber(value, manifest.buildingProfileVersion);
  appendReceiptNumber(value, manifest.buildingRecordCount);
  for (uint32_t count : manifest.buildingProvenanceCounts)
    appendReceiptNumber(value, count);
  if (manifest.formatVersion == 5) {
    appendReceiptNumber(value, manifest.poiProfileVersion);
    appendReceiptNumber(value, manifest.poiIndexProfileVersion);
    appendReceiptNumber(value, manifest.poiRecordCount);
    appendReceiptLine(value,
                      manifest.contoursIncluded ? "included" : "not-included");
    for (uint32_t count : manifest.poiCategoryCounts)
      appendReceiptNumber(value, count);
    for (const std::string &feature : manifest.requestedFeatures)
      appendReceiptLine(value, feature);
    for (const auto &block : manifest.nearbyCoverageBlocks) {
      value += std::to_string(block.x);
      value.push_back(',');
      value += std::to_string(block.y);
      value.push_back('\n');
    }
  }
  if (manifest.formatVersion == 4 ||
      (manifest.formatVersion == 5 && manifest.contoursIncluded)) {
    appendReceiptNumber(value, manifest.topographyProfileVersion);
    appendReceiptLine(value, manifest.contourQualityMode);
    appendReceiptNumber(value, manifest.contourRecordCount);
    appendReceiptNumber(value, manifest.contourPointCount);
    appendReceiptNumber(value, manifest.contourMinorIntervalM);
    appendReceiptNumber(value, manifest.contourIndexIntervalM);
    appendReceiptNumber(value, manifest.contourNoDataMillionths);
    appendReceiptLine(value, manifest.topographySourcePolicySha256);
    appendReceiptLine(value, manifest.topographyIntermediateSha256);
    appendReceiptLine(value, manifest.topographyAttributionSha256);
  }
  appendReceiptLine(value, manifest.minimumFirmwareVersion);
  for (const ManifestFile &file : manifest.files) {
    appendReceiptLine(value, file.path);
    appendReceiptLine(value, file.publishPath);
    appendReceiptNumber(value, file.bytes);
    appendReceiptLine(value, file.sha256);
  }
  return sha256Hex(reinterpret_cast<const uint8_t *>(value.data()),
                   value.size());
}

InstallStatus
MapTransferInstaller::readInstalledManifest(const std::string &root,
                                            MapManifest &manifest,
                                            const std::string *expectedReceipt,
                                            const ReadyStreamMap *observed) const {
  if (!safeActiveRoot(root))
    return fail("installed_root", "installed map root is missing");
  // Only selection has a just-verified receipt for this root. Recheck all
  // markers, then bind the exact text below before accepting the manifest.
  const auto *digest = observed && observed->root == root && expectedReceipt &&
                               observed->manifestReceipt == *expectedReceipt
                           ? expectedReceipt : nullptr;
  const auto rootCheck = checkActiveRoot(root, digest);
  if (rootCheck == RootCheck::IoError)
    return fail("installed_root_read", "installed map root could not be read");
  if (rootCheck != RootCheck::Ready)
    return fail("installed_root", "installed map root is missing");
  std::string text;
  const auto read = readBoundedText(
      joinPath(joinPath(storageRoot_, root), kInstalledManifestFile), text,
      kMaxManifestBytes);
  if (read == TextRead::Error)
    return fail("installed_manifest_read",
                "installed map manifest could not be read");
  if (read != TextRead::Complete) {
    return fail("installed_manifest", "installed map manifest is missing");
  }
  // Bind the exact parsed text, even when the earlier metadata probe
  // succeeded via a backup and a damaged primary is still readable.
  if (expectedReceipt &&
      sha256Hex(reinterpret_cast<const uint8_t *>(text.data()), text.size()) != *expectedReceipt)
    return fail("stream_manifest_receipt", "installed manifest changed");
  return validateManifestText(text, manifest);
}

MapTransferInstaller::RootCheck MapTransferInstaller::checkStreamPayload(
    const std::string &root, const MapManifest &manifest,
    const ActivationProgressCallback &onProgress,
    BlockDigest blockDigest) const {
  const auto directory = joinPath(storageRoot_, root);
  uint64_t verified = 0;
  const uint64_t total = manifest.files.size();
  for (const auto &file : manifest.files) {
    if (!startsWith(file.publishPath, kVectMapPrefix))
      return RootCheck::MissingOrInvalid;
    const auto path = joinPath(directory, file.publishPath.substr(std::strlen(kVectMapPrefix)));
    struct stat st{};
    const auto probe = probePath(path, false, &st);
    if (probe == PathProbe::IoError) return RootCheck::IoError;
    if (probe != PathProbe::Present || static_cast<uint64_t>(st.st_size) != file.bytes)
      return RootCheck::MissingOrInvalid;
    if (blockDigest != BlockDigest::DuringValidation || !isBlockFile(file)) {
      std::string digest;
      const auto hashed = hashFileSha256(path, digest, HashSource::Payload);
      if (hashed == FileHash::IoError) return RootCheck::IoError;
      if (hashed != FileHash::Ok || digest != file.sha256)
        return RootCheck::MissingOrInvalid;
    }
    ++verified;
    if (onProgress && verified * 100 / total != (verified - 1) * 100 / total)
      onProgress({3, 3, verified, total * 6});
  }
  return verified != 0 ? RootCheck::Ready : RootCheck::MissingOrInvalid;
}

bool MapTransferInstaller::streamPayloadMatches(
    const std::string &root, const MapManifest &manifest,
    const ActivationProgressCallback &onProgress) const {
  return checkStreamPayload(root, manifest, onProgress) == RootCheck::Ready;
}

InstallStatus MapTransferInstaller::validateLabelContracts(
    const std::string &root, const MapManifest &manifest,
    bool useManifestPaths, const ActivationProgressCallback &onProgress,
    BlockDigest blockDigest) const try {
  if (manifest.formatVersion != 2 && manifest.formatVersion != 3 &&
      manifest.formatVersion != 4 && manifest.formatVersion != 5)
    return {true, "ok", ""};
  const auto resolvedPath = [&](const ManifestFile &file) {
    if (useManifestPaths)
      return joinPath(root, file.path);
    const std::string prefix = kVectMapPrefix;
    if (!startsWith(file.publishPath, prefix))
      return std::string();
    return joinPath(root, file.publishPath.substr(prefix.size()));
  };

  const ManifestFile *fontFile = nullptr;
  for (const ManifestFile &file : manifest.files) {
    if (isFontAssetPath(file.path, manifest.mapId)) {
      fontFile = &file;
      break;
    }
  }
  if (fontFile == nullptr)
    return fail("label_font_missing", "label-aware map has no FMA1 asset");
  const auto workspace = makeActivationWorkspace<LabelContractWorkspace>();
  auto &buffer = workspace->buffer;
  auto &fontValidator = workspace->font.emplace();
  if (!map_font_asset::validateFile(resolvedPath(*fontFile), buffer.data(),
                                    buffer.size(), fontValidator))
    return fail("label_font_invalid", "label-aware FMA1 asset is invalid");
  const auto font = fontValidator.metadata();
  if (font.languageCount != manifest.labelLanguages.size() ||
      !std::equal(manifest.labelLanguages.begin(), manifest.labelLanguages.end(),
                  fontValidator.languages().begin()))
    return fail("label_languages", "FMA1 languages do not match manifest");
  workspace->font.reset();

  uint64_t buildingRecords = 0;
  std::array<uint64_t, 5> buildingProvenance = {};
  std::string lastBlockPath;
  uint64_t lastBlockBuildings = 0;
#if MAP_POIS_RUNTIME_ENABLED
  uint64_t poiRecords = 0;
  std::array<uint64_t, 5> poiCategories = {};
#endif
  uint64_t contourRecords = 0;
  uint64_t contourPoints = 0;
#if MAP_POIS_RUNTIME_ENABLED
  std::vector<map_poi_index::Entry> expectedPoiIndex;
  const ManifestFile *poiIndexFile = nullptr;
#endif
  // This pass reads every block, which takes minutes on a large map.
  // Report it, and feed the storage heartbeat that keeps an owner waiting.
  uint64_t blocks = 0, validated = 0, reportedPercent = 0;
  for (const ManifestFile &file : manifest.files)
    if (isBlockFile(file)) ++blocks;
  const auto heartbeat = [&] {
    if (storageProgressCallback_) storageProgressCallback_(storageProgressContext_);
  };
  // Feeds `size` bytes to a validator through the workspace buffer. A block or
  // page file is never held in memory: the renderer may be showing a map that
  // leaves less free than one dense block needs.
  enum class Streamed { Ok, ReadFailed, Rejected };
  const auto stream = [&](int input, uint64_t size, auto &validator,
                          Sha256Hasher *digest = nullptr,
                          uint8_t *version = nullptr) {
    bool rejected = false;
    size_t unreported = 0;
    while (size != 0) {
      const size_t count =
          static_cast<size_t>(std::min<uint64_t>(size, buffer.size()));
      if (!descriptor_file::readExact(input, buffer.data(), count))
        return Streamed::ReadFailed;
      if (version) {
        if (count >= 4) *version = buffer[3];
        version = nullptr;
      }
      if (digest) digest->update(buffer.data(), count);
      if (!rejected && !validator.feed(buffer.data(), count)) {
        if (!digest) return Streamed::Rejected;
        // Finish the digest so corruption still reports payload integrity.
        rejected = true;
      }
      size -= count;
      unreported += count;
      if (size != 0 && unreported >= 64U * 1024U) {
        heartbeat();
        unreported = 0;
      }
    }
    return !rejected && validator.finish() ? Streamed::Ok : Streamed::Rejected;
  };
#if MAP_POIS_RUNTIME_ENABLED
  if (manifest.formatVersion == 5)
    expectedPoiIndex.reserve(static_cast<size_t>(
        std::min<uint64_t>(blocks, map_poi_index::kMaximumEntries)));
#endif

  for (const ManifestFile &file : manifest.files) {
#if MAP_POIS_RUNTIME_ENABLED
    if (file.path == std::string(kVectMapPrefix) + manifest.mapId +
                         "/assets/nearby-pois.fpi") {
      if (poiIndexFile != nullptr)
        return fail("poi_index_contract", "duplicate POI index");
      poiIndexFile = &file;
    }
#endif
    if (map_renderer_format::isBuildingPagesPath(file.path)) {
      // The manifest admits a page file only directly after its block, and
      // a paged block carries no inline buildings (FMD1 contract).
      if (manifest.formatVersion < 3 || lastBlockPath.empty() ||
          lastBlockPath != file.path.substr(0, file.path.size() - 4) + ".fmb" ||
          lastBlockBuildings != 0)
        return fail("building_pages_contract", "building pages need an unpaged block");
      const std::string path = resolvedPath(file);
      uint64_t size = 0;
      if (path.empty() || !fileSize(path, size) || size != file.bytes ||
          size > map_building_pages::kMaximumFileBytes)
        return fail("building_pages_open", "could not read building pages");
      FileHandle input(path.c_str(), O_RDONLY);
      if (!input)
        return fail("building_pages_open", "could not read building pages");
      auto &pages = workspace->pages.emplace();
      switch (stream(input.get(), size, pages)) {
      case Streamed::ReadFailed:
        return fail("building_pages_open", "could not read building pages");
      case Streamed::Rejected:
        return fail("building_pages_contract", "building pages are invalid");
      case Streamed::Ok:
        break;
      }
      buildingRecords += pages.records();
      for (size_t index = 0; index < buildingProvenance.size(); ++index)
        buildingProvenance[index] += pages.provenance()[index];
      workspace->pages.reset();
      heartbeat();
      lastBlockPath.clear();
      continue;
    }
    if (!isBlockFile(file)) continue;
    const std::string path = resolvedPath(file);
    if (path.empty())
      return fail("label_block_path", "label-aware block path is invalid");
    const bool verify = blockDigest == BlockDigest::DuringValidation;
    const auto readFailure = [&] {
      return verify
          ? fail("stream_payload_integrity", "installed map payload does not match manifest")
          : fail("label_block_open", "could not read label-aware FMB block");
    };
    uint64_t size = 0;
    if (!fileSize(path, size) || size == 0 ||
        size > map_block_format::kMaximumBlockBytes || (verify && size != file.bytes))
      return readFailure();
    FileHandle input(path.c_str(), O_RDONLY);
    if (!input) return readFailure();
    const uint8_t expectedBlockVersion =
        manifest.formatVersion == 5
            ? 6
            : (manifest.formatVersion == 4
            ? 5
            : (manifest.formatVersion == 3 ? 4 : 3));
    // Capture the version from the first chunk. A failed read or digest
    // must take precedence over a format error in untrusted bytes.
    uint8_t version = 0;
    workspace->references.reset();
    auto &block = workspace->block.emplace("block.fmb", &workspace->references);
    if (verify) workspace->digest = Sha256Hasher{};
    const Streamed streamed = stream(input.get(), size, block,
                                     verify ? &workspace->digest : nullptr, &version);
    if (streamed == Streamed::ReadFailed ||
        (verify && (descriptor_file::readSome(input.get(), buffer.data(), 1) != 0 ||
                    workspace->digest.finalHex() != file.sha256)))
      return readFailure();
    if (size < 4 || version != expectedBlockVersion)
      return fail("label_block_version",
                  "map block version does not match renderer target");
    if (streamed != Streamed::Ok ||
        workspace->references.profileFingerprint != font.profileFingerprint ||
        !workspace->references.resolve(font.distinctGlyphCount, font.languageCount))
      return fail("label_block_contract",
                  "FMB label references do not match FMA1");
    if (manifest.formatVersion >= 3) {
      buildingRecords += block.buildings().records();
      for (size_t index = 0; index < buildingProvenance.size(); ++index)
        buildingProvenance[index] += block.buildings().provenance()[index];
      lastBlockBuildings = block.buildings().records();
    }
    lastBlockPath = file.path;
#if MAP_POIS_RUNTIME_ENABLED
    if (manifest.formatVersion == 5) {
      int32_t blockX = 0, blockY = 0;
      if (!map_poi_index::blockFromPath(manifest.mapId, file.path,
                                         blockX, blockY))
        return fail("poi_index_contract", "bad POI block path");
      map_poi_index::Entry entry;
      entry.categoryCounts = block.poiCategories();
      for (size_t category = 0; category < entry.categoryCounts.size(); ++category) {
        const uint16_t count = entry.categoryCounts[category];
        poiRecords += count;
        poiCategories[category] += count;
        if (count != 0)
          entry.categoryMask |= 1U << category;
      }
      if (entry.categoryMask != 0) {
        if (expectedPoiIndex.size() >= map_poi_index::kMaximumEntries)
          return fail("poi_index_contract", "index entry limit exceeded");
        const auto section = block.section(map_block_format::SectionType::Pois);
        entry.blockX = blockX;
        entry.blockY = blockY;
        entry.sectionOffset = section.offset;
        entry.sectionBytes = section.length;
        expectedPoiIndex.push_back(entry);
      }
    }
#endif
    if (manifest.formatVersion >= 4) {
      const auto &contours = block.contours();
      if (manifest.formatVersion == 5 && !manifest.contoursIncluded) {
        if (contours.records() != 0 || contours.points() != 0 ||
            contours.minorInterval() != 20 || contours.indexInterval() != 100)
          return fail("contour_block_contract", "map without elevation has contours");
      } else if (contours.minorInterval() != manifest.contourMinorIntervalM ||
                 contours.indexInterval() != manifest.contourIndexIntervalM) {
        return fail("contour_block_contract", "contour intervals do not match manifest");
      }
      contourRecords += contours.records();
      contourPoints += contours.points();
    }
    ++validated;
    heartbeat();
    if (onProgress && validated * 100 / blocks != reportedPercent) {
      reportedPercent = validated * 100 / blocks;
      onProgress({1, 1, validated, blocks});
    }
  }
  if (manifest.formatVersion >= 3) {
    if (buildingRecords != manifest.buildingRecordCount)
      return fail("building_block_contract", "FMB building counts do not match manifest");
    for (size_t index = 0; index < buildingProvenance.size(); ++index)
      if (buildingProvenance[index] != manifest.buildingProvenanceCounts[index])
        return fail("building_block_contract", "FMB building counts do not match manifest");
  }
#if MAP_POIS_RUNTIME_ENABLED
  if (manifest.formatVersion == 5) {
    if (poiRecords != manifest.poiRecordCount)
      return fail("poi_block_contract", "POI counts mismatch");
    for (size_t index = 0; index < poiCategories.size(); ++index)
      if (poiCategories[index] != manifest.poiCategoryCounts[index])
        return fail("poi_block_contract", "POI counts mismatch");
    if (poiIndexFile == nullptr)
      return fail("poi_index_contract", "POI index missing");
    std::sort(expectedPoiIndex.begin(), expectedPoiIndex.end(),
              [](const auto &left, const auto &right) {
                return left.blockX < right.blockX ||
                       (left.blockX == right.blockX &&
                        left.blockY < right.blockY);
              });
    for (size_t index = 1; index < expectedPoiIndex.size(); ++index)
      if (expectedPoiIndex[index].blockX == expectedPoiIndex[index - 1].blockX &&
          expectedPoiIndex[index].blockY == expectedPoiIndex[index - 1].blockY)
        return fail("poi_index_contract", "duplicate POI blocks");
    const std::string indexPath = resolvedPath(*poiIndexFile);
    MapReadFile input(indexPath, true);
    if (!input || input.tell() < static_cast<long>(map_poi_index::kHeaderBytes) ||
        static_cast<uint64_t>(input.tell()) > map_poi_index::kMaximumBytes)
        return fail("poi_index_contract", "POI index unreadable");
    const size_t indexBytes = static_cast<size_t>(input.tell());
    input.seek(0);
    struct CompareContext {
      const std::vector<map_poi_index::Entry> *expected;
      size_t next = 0;
    } context{&expectedPoiIndex, 0};
    auto compare = [](const map_poi_index::Entry &actual,
                      void *opaque) -> bool {
      auto &state = *static_cast<CompareContext *>(opaque);
      if (state.next >= state.expected->size()) return false;
      const auto &expected = (*state.expected)[state.next++];
      return actual.blockX == expected.blockX &&
             actual.blockY == expected.blockY &&
             actual.categoryMask == expected.categoryMask &&
             actual.categoryCounts == expected.categoryCounts &&
             actual.sectionOffset == expected.sectionOffset &&
             actual.sectionBytes == expected.sectionBytes;
    };
    map_poi_index::StreamValidator validator(compare, &context);
    for (size_t remaining = indexBytes; remaining != 0;) {
      const size_t size = std::min(remaining, buffer.size());
      input.read(reinterpret_cast<char *>(buffer.data()), size);
      if (!input || !validator.feed(buffer.data(), size))
        return fail("poi_index_contract", "index does not match blocks");
      remaining -= size;
    }
    if (!validator.finish() || context.next != expectedPoiIndex.size())
      return fail("poi_index_contract", "incomplete or corrupt index");
  }
#endif
  if ((manifest.formatVersion == 4 || manifest.contoursIncluded) &&
      (contourRecords != manifest.contourRecordCount ||
       contourPoints != manifest.contourPointCount))
    return fail("contour_block_contract", "contour counts do not match manifest");
  return {true, "ok", ""};
}
catch (const std::bad_alloc &) {
  return {false, "out_of_memory", ""};
}

MapTransferInstaller::RootCheck MapTransferInstaller::checkInstalledMapReceipt(
    const std::string &root, const MapManifest &manifest,
    bool verifyInstalledManifest) const {
  const std::string expectedReceipt = manifestReceipt(manifest);
  if (verifyInstalledManifest) {
    MapManifest installedManifest;
    const InstallStatus status = readInstalledManifest(root, installedManifest);
    if (!status.ok) {
      return (status.code == "installed_root_read" ||
              status.code == "installed_manifest_read")
                 ? RootCheck::IoError
                 : RootCheck::MissingOrInvalid;
    }
    if (manifestReceipt(installedManifest) != expectedReceipt)
      return RootCheck::MissingOrInvalid;
  }
  const std::string rootPath = joinPath(storageRoot_, root);
  std::string receipt;
  const auto receiptRead =
      readBoundedText(joinPath(rootPath, kInstalledReceiptFile), receipt, 64);
  if (receiptRead == TextRead::Error)
    return RootCheck::IoError;
  if (receiptRead != TextRead::Complete || receipt != expectedReceipt)
    return RootCheck::MissingOrInvalid;
  const std::string publishPrefix = kVectMapPrefix;
  for (const ManifestFile &file : manifest.files) {
    if (!startsWith(file.publishPath, publishPrefix))
      return RootCheck::MissingOrInvalid;
    const std::string relative = file.publishPath.substr(publishPrefix.size());
    const std::string path = joinPath(rootPath, relative);
    struct stat st{};
    const auto probe = probePath(path, false, &st);
    if (probe == PathProbe::IoError)
      return RootCheck::IoError;
    if (probe != PathProbe::Present || st.st_size < 0 ||
        static_cast<uint64_t>(st.st_size) != file.bytes)
      return RootCheck::MissingOrInvalid;
  }
  return RootCheck::Ready;
}

MapTransferInstaller::RootCheck MapTransferInstaller::checkInstalledMapContents(
    const std::string &root, const MapManifest &manifest,
    bool verifyInstalledManifest) const {
  const RootCheck receiptCheck =
      checkInstalledMapReceipt(root, manifest, verifyInstalledManifest);
  if (receiptCheck != RootCheck::Ready)
    return receiptCheck;
  const std::string rootPath = joinPath(storageRoot_, root);
  const std::string publishPrefix = kVectMapPrefix;
  for (const ManifestFile &file : manifest.files) {
    const std::string relative = file.publishPath.substr(publishPrefix.size());
    const std::string path = joinPath(rootPath, relative);
    std::string actual;
    const auto hashed = hashFileSha256(path, actual, HashSource::Payload);
    if (hashed == FileHash::IoError)
      return RootCheck::IoError;
    if (hashed != FileHash::Ok)
      return RootCheck::MissingOrInvalid;
    std::transform(actual.begin(), actual.end(), actual.begin(), ::tolower);
    std::string expected = file.sha256;
    std::transform(expected.begin(), expected.end(), expected.begin(),
                   ::tolower);
    if (actual != expected)
      return RootCheck::MissingOrInvalid;
  }
  return RootCheck::Ready;
}

bool MapTransferInstaller::installedMapReceiptMatches(
    const std::string &root, const MapManifest &manifest) const {
  return checkInstalledMapReceipt(root, manifest, true) == RootCheck::Ready;
}

bool MapTransferInstaller::installedMapContentsMatch(
    const std::string &root, const MapManifest &manifest) const {
  return checkInstalledMapContents(root, manifest, true) == RootCheck::Ready;
}

MapTransferInstaller::RootCheck MapTransferInstaller::checkAnchorSelection(
    const ActiveMapSelection &selection, AnchorPayload payload,
    std::string *failedRoot) const {
  if (failedRoot) failedRoot->clear();
  const auto verified = [&](const std::string &root, const std::string &mapId,
                            const std::string &receipt, const std::string &signedReceipt,
                            const MapTargetMetadata &target) -> RootCheck {
    const std::string prefix="/VECTMAP/.maps/";
    if (!startsWith(root,prefix) || !isHexSha256(receipt) || !isHexSha256(signedReceipt))
      return RootCheck::MissingOrInvalid;
    const auto rootState = checkActiveRoot(root);
    if (rootState != RootCheck::Ready) return rootState;
    struct Workspace { ReadyStreamMap ready; MapManifest manifest; };
    const auto workspace = makeActivationWorkspace<Workspace>();
    auto &ready = workspace->ready;
    const auto readyStatus = readReadyStreamMap(root.substr(prefix.size()), ready);
    if (!readyStatus.ok)
      return readyStatus.code == "stream_ready_read"
                 ? RootCheck::IoError : RootCheck::MissingOrInvalid;
    if (ready.root!=root || ready.mapId!=mapId ||
        ready.manifestReceipt!=receipt || ready.signedManifestReceipt!=signedReceipt)
      return RootCheck::MissingOrInvalid;
    auto &manifest = workspace->manifest;
    const auto manifestStatus = readInstalledManifest(root, manifest, &receipt);
    if (!manifestStatus.ok)
      return (manifestStatus.code == "installed_root_read" ||
              manifestStatus.code == "installed_manifest_read")
                 ? RootCheck::IoError : RootCheck::MissingOrInvalid;
    if (manifest.mapId!=mapId ||
        (!targetMetadataEmpty(target) && !targetMetadataMatches(target,targetMetadata(manifest))))
      return RootCheck::MissingOrInvalid;
    const std::string rootPath = joinPath(storageRoot_, root);
    const auto contentsProbe = probeMarker(rootPath, root_state::Marker::ContentsCheck);
    if (contentsProbe == MarkerProbe::IoError) return RootCheck::IoError;
    if (contentsProbe == MarkerProbe::Present) {
      const std::string markerPath =
          root_state::markerPath(rootPath, root_state::Marker::ContentsCheck);
      std::string text;
      auto read = readBoundedText(markerPath, text, 16);
      if (read == TextRead::Missing)
        read = readBoundedText(markerPath + ".bak", text, 16);
      if (read == TextRead::Error) return RootCheck::IoError;
      if (read == TextRead::Complete &&
          root_state::parseContentsMarker(text) == root_state::ContentsState::Damaged)
        return RootCheck::MissingOrInvalid;
    }
    if (payload == AnchorPayload::Contents)
      return checkStreamPayload(root, manifest);
    for (const auto &file : manifest.files) {
      if (!startsWith(file.publishPath, kVectMapPrefix))
        return RootCheck::MissingOrInvalid;
      struct stat st{};
      const auto probe = probePath(
          joinPath(rootPath, file.publishPath.substr(std::strlen(kVectMapPrefix))),
          false, &st);
      if (probe == PathProbe::IoError) return RootCheck::IoError;
      if (probe != PathProbe::Present || static_cast<uint64_t>(st.st_size) != file.bytes)
        return RootCheck::MissingOrInvalid;
    }
    return RootCheck::Ready;
  };
  const auto primary = verified(selection.root,selection.mapId,selection.manifestReceipt,
                                selection.signedManifestReceipt,selection.target);
  if (primary != RootCheck::Ready) {
    if (failedRoot) *failedRoot = selection.root;
    return primary;
  }
  if (selection.previousRoot.empty()) return RootCheck::Ready;
  const auto previous = verified(selection.previousRoot,selection.previousMapId,
                                 selection.previousManifestReceipt,
                                 selection.previousSignedManifestReceipt,
                                 selection.previousTarget);
  if (previous != RootCheck::Ready && failedRoot) *failedRoot = selection.previousRoot;
  return previous;
}

bool MapTransferInstaller::anchorSelectionVerified(const ActiveMapSelection &selection,
                                                   AnchorPayload payload) const {
  return checkAnchorSelection(selection, payload) == RootCheck::Ready;
}

bool MapTransferInstaller::selectionAnchorProtectsRoot(const std::string &root) const {
  for (unsigned slot=0;slot<2;++slot) {
    std::string bytes;
    const auto path=joinPath(storageRoot_,"/VECTMAP/.selection-anchor-"+std::to_string(slot));
    const auto read = readBoundedText(path, bytes, selection_anchor::kMaximumBytes);
    if (read == TextRead::Missing) continue;
    if (read != TextRead::Complete) return true; // Oversized/unreadable evidence is not disposable.
    selection_anchor::Record record;
    const auto decoded=selection_anchor::decode(bytes,record);
    if (decoded==selection_anchor::Decode::Unsupported) return true; // No destructive downgrade.
    // Another board's anchor can never be restored here, so it keeps no map.
    if (decoded==selection_anchor::Decode::Valid && !record.device.empty() &&
        record.device!=operationDeviceID_) continue;
    ActiveMapSelection selection;
    if (decoded==selection_anchor::Decode::Valid && parseActiveMapText(record.selection,selection).ok &&
        (selection.root==root || selection.previousRoot==root)) return true;
  }
  return false;
}

// The canonical bytes of the pointer and of the selection inside an anchor.
static std::string activeMapText(const ActiveMapSelection &selection,
                                 const std::string &anchorStamp) {
  std::string json = std::string("{\"mapId\":\"") +
                     jsonEscape(selection.mapId) + "\",\"sessionId\":\"" +
                     jsonEscape(selection.sessionId) + "\",\"root\":\"" +
                     jsonEscape(selection.root) + "\"" +
                     targetMetadataJson(selection.target, "");
  if (!selection.previousRoot.empty()) {
    json += ",\"previousMapId\":\"" + jsonEscape(selection.previousMapId) +
            "\",\"previousSessionId\":\"" +
            jsonEscape(selection.previousSessionId) + "\",\"previousRoot\":\"" +
            jsonEscape(selection.previousRoot) + "\"" +
            targetMetadataJson(selection.previousTarget, "previous");
    if (!selection.previousManifestReceipt.empty()) {
      json += ",\"previousManifestReceipt\":\"" +
              selection.previousManifestReceipt +
              "\",\"previousSignedManifestReceipt\":\"" +
              selection.previousSignedManifestReceipt + "\"";
    }
  }
  if (!selection.manifestReceipt.empty()) {
    json += ",\"manifestReceipt\":\"" + selection.manifestReceipt +
            "\",\"signedManifestReceipt\":\"" +
            selection.signedManifestReceipt + "\"";
  }
  if (!anchorStamp.empty()) {
    const auto bytes = anchorStamp + json;
    json += ",\"anchorStamp\":\"" +
            sha256Hex(reinterpret_cast<const uint8_t *>(bytes.data()), bytes.size()) + "\"";
  }
  json += "}\n";
  return json;
}

// What both anchor slots say to this board. Unreadable, newer-schema or
// contradicting evidence fails the read; no caller may write over it.
struct MapTransferInstaller::AnchorSlots {
  uint64_t highest=0, foreign=0;
  unsigned newest=1;
  // This board's own selection text per slot, empty for any other content.
  std::string selection[2];
};

bool MapTransferInstaller::readAnchorSlots(AnchorSlots &slots) const {
  for(unsigned slot=0;slot<2;++slot) {
    std::string bytes;
    const auto path=joinPath(storageRoot_,"/VECTMAP/.selection-anchor-"+std::to_string(slot));
    // An oversized or short file fails without a failed call; it reports 0.
    errno=0;
    const auto read = readBoundedText(path, bytes, selection_anchor::kMaximumBytes);
    if (read == TextRead::Missing) continue;
    if (read != TextRead::Complete) {
      noteStorageWriteFailure("anchor_slot_read", read == TextRead::Error ? errno : 0);
      return false;
    }
    selection_anchor::Record record;
    const auto decoded=selection_anchor::decode(bytes,record);
    if(decoded==selection_anchor::Decode::Unsupported) {
      noteStorageWriteFailure("anchor_slot_unsupported", 0);
      return false;
    }
    if(decoded!=selection_anchor::Decode::Valid) continue;
    // A card moved from another board keeps that board's anchors. They are
    // not this device's evidence and must not block its selections. This
    // board's anchors replace them one slot at a time and are numbered above
    // them, so recovery uses this board's anchor from its first selection on.
    if(!record.device.empty() && record.device!=operationDeviceID_) {
      slots.foreign=std::max(slots.foreign,record.sequence);
      continue;
    }
    if(record.sequence==slots.highest && record.selection!=slots.selection[slots.newest]) {
      noteStorageWriteFailure("anchor_slot_duplicate", 0);
      return false;
    }
    if(record.sequence>slots.highest) { slots.highest=record.sequence; slots.newest=slot; }
    slots.selection[slot]=std::move(record.selection);
  }
  return true;
}

// Overwrites one slot in place. No rename or backup deletion can destroy the
// other verified record. Readback proves consistency, NOT SD persistence.
bool MapTransferInstaller::writeSelectionAnchor(
    unsigned slot, uint64_t sequence, const std::string &sessionId,
    const std::string &selection) const {
  std::string bytes;
  {
    const auto ready = makeActivationWorkspace<ReadyStreamMap>();
    if (!readReadyStreamMap(sessionId,*ready).ok) {
      noteStorageWriteFailure("anchor_ready", 0);
      return false;
    }
    bytes=selection_anchor::encode({sequence,operationDeviceID_,ready->operationID,selection});
  }
  const auto path=joinPath(storageRoot_,"/VECTMAP/.selection-anchor-"+std::to_string(slot));
  if (bytes.empty()) {
    noteStorageWriteFailure("anchor_encode", 0);
    return false;
  }
  if (!writeTextFile(path,bytes)) {
    noteStorageWriteFailure("anchor_write", 0);
    return false;
  }
  std::string readback;
  selection_anchor::Record decoded;
  errno=0;
  if (!readTextFile(path,readback,selection_anchor::kMaximumBytes)) {
    noteStorageWriteFailure("anchor_readback", errno);
    return false;
  }
  const bool consistent = readback==bytes &&
      selection_anchor::decode(readback,decoded)==selection_anchor::Decode::Valid;
  if (!consistent) noteStorageWriteFailure("anchor_readback", 0);
  return consistent;
}

bool MapTransferInstaller::persistPredecessorAnchor(
    const ActiveMapSelection &incoming, std::string &anchorStamp) const {
  // Same-root refreshes and rollback writes cannot bless a provisional map as
  // a predecessor. Only preserve the canonical predecessor explicitly named
  // by a replacement transaction; never scan ready roots to manufacture one.
  AnchorSlots slots;
  if (!readAnchorSlots(slots)) return false;
  if (incoming.previousRoot.empty() || incoming.previousRoot==incoming.root) return true;
  struct Workspace { ActiveMapSelection prior, newest; };
  const auto workspace = makeActivationWorkspace<Workspace>();
  auto &prior = workspace->prior;
  if (!readActiveMap(prior).ok || prior.root!=incoming.previousRoot ||
      prior.mapId!=incoming.previousMapId || prior.manifestReceipt!=incoming.previousManifestReceipt ||
      prior.signedManifestReceipt!=incoming.previousSignedManifestReceipt) return true;
  // The newest record may already name exactly this predecessor on its own, as
  // it does after a removal. That record is worth more than one that also needs
  // the map before it, and the other record keeps leading to a different map.
  const auto &newest = workspace->newest;
  if (slots.highest>slots.foreign &&
      parseActiveMapText(slots.selection[slots.newest],workspace->newest).ok &&
      newest.previousRoot.empty() && newest.root==prior.root && newest.mapId==prior.mapId &&
      newest.manifestReceipt==prior.manifestReceipt &&
      newest.signedManifestReceipt==prior.signedManifestReceipt) return true;
  // A map that still owes its full read takes no slot from another record of
  // this board. A quick series of switches would otherwise replace both good
  // records with maps nobody has read.
  if (!slots.selection[slots.newest ^ 1U].empty()) {
    const auto state = contentsState(prior.root);
    if (state != root_state::ContentsState::Settled) {
      if (state == root_state::ContentsState::Pending &&
          slots.highest > slots.foreign && !incoming.manifestReceipt.empty())
        anchorStamp = anchorGeneration(operationDeviceID_, slots.highest,
                                       slots.selection[slots.newest]);
      return true;
    }
  }
  const bool alone = !prior.previousRoot.empty() &&
      contentsState(prior.previousRoot) != root_state::ContentsState::Settled;
  if (alone) {
    prior.previousMapId.clear(); prior.previousSessionId.clear(); prior.previousRoot.clear();
    prior.previousTarget = {};
    prior.previousManifestReceipt.clear(); prior.previousSignedManifestReceipt.clear();
  }
  // Unsigned legacy /VECTMAP state is not invented into a verified anchor.
  if (!anchorSelectionVerified(prior, AnchorPayload::Sizes)) return true;
  std::string selection;
  errno=0;
  if (alone) selection=activeMapText(prior);
  else if (!readTextFile(joinPath(storageRoot_,kActiveMapFile),selection,kActiveMapBytes)) {
    noteStorageWriteFailure("anchor_active_read", errno);
    return false;
  }
  // Anchors keep the size older firmware reads, or a downgrade would fail
  // every activation. A larger predecessor keeps journal and backup recovery.
  if (selection.size()>selection_anchor::kMaximumSelectionBytes) return true;
  if (slots.highest>slots.foreign && slots.selection[slots.newest]==selection) return true;
  const auto sequence=std::max(slots.highest,slots.foreign);
  if (sequence==std::numeric_limits<uint64_t>::max()) {
    noteStorageWriteFailure("anchor_sequence", 0);
    return false;
  }
  return writeSelectionAnchor(slots.newest^1U,sequence+1,prior.sessionId,selection);
}

InstallStatus MapTransferInstaller::releaseRetainedMap(const std::string &root) const {
  struct Workspace {
    ActiveMapSelection active, record, candidate;
    const ActiveMapSelection none;
    // The selected map and then the kept ones, newest first, each on its own.
    std::vector<ActiveMapSelection> maps;
    AnchorSlots slots;
  };
  const auto workspace = makeActivationWorkspace<Workspace>();
  auto &active = workspace->active;
  auto &candidate = workspace->candidate;
  auto &maps = workspace->maps;
  auto &slots = workspace->slots;
  const auto &none = workspace->none;
  // The predecessor that a selection names, as a selection of its own.
  const auto predecessor = [&](const ActiveMapSelection &selection) {
    candidate = none;
    candidate.mapId = selection.previousMapId; candidate.sessionId = selection.previousSessionId;
    candidate.root = selection.previousRoot; candidate.target = selection.previousTarget;
    candidate.manifestReceipt = selection.previousManifestReceipt;
    candidate.signedManifestReceipt = selection.previousSignedManifestReceipt;
  };
  const auto setPredecessor = [](ActiveMapSelection &selection, const ActiveMapSelection &value) {
    selection.previousMapId = value.mapId; selection.previousSessionId = value.sessionId;
    selection.previousRoot = value.root; selection.previousTarget = value.target;
    selection.previousManifestReceipt = value.manifestReceipt;
    selection.previousSignedManifestReceipt = value.signedManifestReceipt;
  };
  // Recovery reads the contents of a map before it restores one, so the rider
  // does not wait for that now. The selected map may still owe its first full
  // read; a map that is known to be damaged is not kept.
  const auto keep = [&]() {
    if (candidate.root.empty() || candidate.root == root) return;
    for (const auto &map : maps) if (map.root == candidate.root) return;
    if (anchorSelectionVerified(candidate, AnchorPayload::Sizes)) maps.push_back(candidate);
  };
  const auto status = readActiveMap(active);
  if (!status.ok && status.code != "active_missing") return status;
  if (!readAnchorSlots(slots)) return fail("library_in_use", "recovery records are not readable");
  const bool pointerNamesRoot = status.ok && active.previousRoot == root;
  if (status.ok) {
    candidate = active; setPredecessor(candidate, none);
    keep();
    // Without the removed map, recovery depends on the selected one.
    if (maps.empty()) return fail("library_in_use", "selected map may still need its fallback");
    predecessor(active);
    keep();
  }
  auto &record = workspace->record;
  bool namesRoot[2] = {};
  for (const unsigned slot : {slots.newest, slots.newest ^ 1U}) {
    if (slots.selection[slot].empty() || !parseActiveMapText(slots.selection[slot], record).ok) continue;
    namesRoot[slot] = record.root == root || record.previousRoot == root;
    candidate = record; setPredecessor(candidate, none);
    keep();
    predecessor(record);
    keep();
  }
  const auto older = slots.newest ^ 1U;
  if (maps.empty()) {
    // No recorded map is left at all, so the card goes back to having no
    // records. Another board's older one goes first: left alone it would count
    // as the newest evidence and refuse recovery.
    const bool superseded = slots.highest > slots.foreign;
    for (const unsigned slot : {older, slots.newest})
      if ((superseded || !slots.selection[slot].empty()) &&
          !removeTree(joinPath(storageRoot_, "/VECTMAP/.selection-anchor-" + std::to_string(slot))))
        return fail("library_remove", "could not release the map from recovery");
    return {true, "ok", ""};
  }
  const auto sequence = std::max(slots.highest, slots.foreign);
  if (sequence > std::numeric_limits<uint64_t>::max() - 2)
    return fail("library_in_use", "recovery records cannot be rewritten");
  // A record counts only while every map it names is intact. Each one therefore
  // names a single map, and damage to one map cannot take the other's record.
  // The newest names the selected map, so that a pointer lost in any later step
  // brings the same map back. Until it is complete, the other slot and the
  // pointer still name files that are all present. Without a pointer the other
  // slot is all there is, so the first write takes one that names the removed,
  // damaged map and never the last good record.
  const auto &fallback = maps.size() > 1 ? maps[1] : maps[0];
  const unsigned first = status.ok || namesRoot[older] ? older : slots.newest;
  if (!writeSelectionAnchor(first, sequence + 2, maps[0].sessionId, activeMapText(maps[0])) ||
      !writeSelectionAnchor(first ^ 1U, sequence + 1, fallback.sessionId, activeMapText(fallback)))
    return fail("library_remove", "could not release the map from recovery");
  if (!pointerNamesRoot) return {true, "ok", ""};
  setPredecessor(active, maps.size() > 1 ? maps[1] : none);
  if (writeActiveMap(active)) return {true, "ok", ""};
  // A failed readback is ambiguous. The selection is the same either way, and
  // the map's files stay until a retry has written every record.
  const auto recovered = recoverActiveSelection();
  return recovered.ok ? fail("library_remove", "could not release the map from the selection") : recovered;
}

bool MapTransferInstaller::recoveryMemoryAvailable() const {
#if defined(ESP_PLATFORM)
  // Like the recorder, leave enough DMA memory for an SDMMC bounce buffer.
  // An allocation failure in the SD stack can surface as an ordinary EIO.
  return ride_diagnostics::storage_policy::admitsBackgroundIo({
      static_cast<uint32_t>(heap_caps_get_free_size(MALLOC_CAP_DMA)),
      static_cast<uint32_t>(heap_caps_get_largest_free_block(MALLOC_CAP_DMA))});
#else
  return true;
#endif
}

bool MapTransferInstaller::noteSustainedReadFailure(
    ReadFailureKind kind, const std::string &target, int errorNumber) const {
  // Resource pressure (especially an exhausted VFS descriptor pool) can
  // prevent every open on a healthy card. Never quarantine on that evidence.
  if ((errorNumber != EIO && errorNumber != EACCES && errorNumber != EPERM &&
       errorNumber != EISDIR) || !recoveryMemoryAvailable()) {
    clearSustainedReadFailure(kind, target);
    return false;
  }
  auto &table = sustainedReadFailureTable();
  std::lock_guard<std::mutex> lock(table.mutex);
  const uint8_t kindValue = static_cast<uint8_t>(kind);
  size_t evictIndex = 0;
  uint64_t oldestTouch = std::numeric_limits<uint64_t>::max();
  for (size_t i = 0; i < table.entries.size(); ++i) {
    auto &entry = table.entries[i];
    if (entry.count != 0 && entry.storageRoot == storageRoot_ &&
        entry.kind == kindValue && entry.target == target) {
      if (entry.errorNumber == errorNumber) {
        if (entry.count < kSustainedReadFailureThreshold)
          ++entry.count;
      } else {
        entry.errorNumber = errorNumber;
        entry.count = 1;
      }
      entry.lastTouched = ++table.clock;
      return entry.count >= kSustainedReadFailureThreshold;
    }
    if (entry.count == 0) {
      evictIndex = i;
      oldestTouch = 0;
    } else if (oldestTouch != 0 && entry.lastTouched < oldestTouch) {
      oldestTouch = entry.lastTouched;
      evictIndex = i;
    }
  }
  auto &slot = table.entries[evictIndex];
  slot.storageRoot = storageRoot_;
  slot.kind = kindValue;
  slot.target = target;
  slot.errorNumber = errorNumber;
  slot.count = 1;
  slot.lastTouched = ++table.clock;
  return slot.count >= kSustainedReadFailureThreshold;
}

void MapTransferInstaller::clearSustainedReadFailure(
    ReadFailureKind kind, const std::string &target) const {
  auto &table = sustainedReadFailureTable();
  std::lock_guard<std::mutex> lock(table.mutex);
  const uint8_t kindValue = static_cast<uint8_t>(kind);
  for (auto &entry : table.entries) {
    if (entry.count != 0 && entry.storageRoot == storageRoot_ &&
        entry.kind == kindValue && entry.target == target) {
      entry = {};
    }
  }
}

// Each store has one selection and one activation journal. End their retry
// streaks only after recovery commits, even if a later install reuses the ID.
// Include roots reached through backups or anchors in the same incident.
void MapTransferInstaller::clearRootRecoveryFailures() const {
  auto &table = sustainedReadFailureTable();
  std::lock_guard<std::mutex> lock(table.mutex);
  for (auto &entry : table.entries) {
    if (!entry.count || entry.storageRoot != storageRoot_)
      continue;
    const auto kind = static_cast<ReadFailureKind>(entry.kind);
    if (kind == ReadFailureKind::ActiveRoot || kind == ReadFailureKind::RollbackRoot ||
        kind == ReadFailureKind::TransactionNewPayload ||
        kind == ReadFailureKind::ActiveBackup || kind == ReadFailureKind::AnchorTarget)
      entry = {};
  }
}

bool MapTransferInstaller::isSustainedReadFailure(
    ReadFailureKind kind, const std::string &target) const {
  auto &table = sustainedReadFailureTable();
  std::lock_guard<std::mutex> lock(table.mutex);
  const uint8_t kindValue = static_cast<uint8_t>(kind);
  for (const auto &entry : table.entries) {
    if (entry.count >= kSustainedReadFailureThreshold &&
        entry.storageRoot == storageRoot_ && entry.kind == kindValue &&
        entry.target == target) {
      return true;
    }
  }
  return false;
}

// Keep every affected file or directory. Search for a free suffix rather
// than rotating away another incident. Exponential probing followed by binary
// subdivision bounds the number of FAT lookups even on a well-used card.
// Gaps from manual cleanup are fine: only the chosen name must be absent.
bool MapTransferInstaller::moveToQuarantine(
    const std::string &path, const std::string &prefix) const {
  uint32_t low = 0, high = 0;
  for (;;) {
    const auto probe = probePath(prefix + std::to_string(high), false);
    if (probe == PathProbe::IoError)
      return false;
    if (probe == PathProbe::Missing)
      break;
    if (high > UINT32_MAX / 2)
      return false;
    low = high + 1;
    high = high ? high * 2 : 1;
  }
  while (low < high) {
    const auto mid = low + (high - low) / 2;
    const auto probe = probePath(prefix + std::to_string(mid), false);
    if (probe == PathProbe::IoError)
      return false;
    if (probe == PathProbe::Missing)
      high = mid;
    else
      low = mid + 1;
  }
  const auto destination = prefix + std::to_string(high);
  return renameStoragePath(path.c_str(), destination.c_str()) == 0;
}

bool MapTransferInstaller::quarantineUnreadableFileByRename(
    const std::string &path) const {
  return moveToQuarantine(path, path + ".unreadable-");
}

bool MapTransferInstaller::quarantineUnreadableBytes(
    const std::string &path, const std::string &bytes) const {
  // Preserve the original first slot. For later records a stable name makes
  // a retry after an interrupted cleanup idempotent without scanning the card.
  const auto prefix = path + ".unreadable-";
  for (bool first : {true, false}) {
    const auto destination = prefix + (first ? "0" : sha256Hex(
        reinterpret_cast<const uint8_t *>(bytes.data()), bytes.size()));
    const auto probe = probePath(destination, false);
    if (probe == PathProbe::IoError)
      return false;
    if (probe == PathProbe::WrongType)
      continue;
    if (probe == PathProbe::Missing && !writeTextFileAtomic(destination, bytes))
      return false;
    std::string preserved;
    if (readBoundedText(destination, preserved, kActivationTransactionBytes) ==
            TextRead::Complete &&
        preserved == bytes)
      return true;
    if (probe == PathProbe::Missing)
      return false;
  }
  return false;
}

bool MapTransferInstaller::quarantineUnreadableStreamRoot(
    const std::string &sessionId) const {
  if (!safeId(sessionId))
    return false;
  const std::string source =
      joinPath(storageRoot_, std::string("/VECTMAP/.maps/") + sessionId);
  const auto sourceProbe = probePath(source, true);
  if (sourceProbe == PathProbe::Missing)
    return true;
  if (sourceProbe != PathProbe::Present)
    return false;
  const std::string quarantineDir =
      joinPath(storageRoot_, "/VECTMAP/.unreadable-maps");
  if (!mkdirs(quarantineDir))
    return false;
  return moveToQuarantine(source, joinPath(quarantineDir, sessionId + "-"));
}

bool MapTransferInstaller::hasQuarantinedActivePointer() const {
  const auto directory = joinPath(storageRoot_, "/VECTMAP");
  std::unique_ptr<DIR, DirectoryCloser> entries(::opendir(directory.c_str()));
  if (!entries)
    return errno != ENOENT;
  for (;;) {
    errno = 0;
    const auto *entry = ::readdir(entries.get());
    if (!entry)
      return errno != 0;
    if (startsWith(entry->d_name, "active-map.json.unreadable-"))
      return true;
  }
}

void MapTransferInstaller::evaluateSelectionAnchors(AnchorEvaluation &eval) const {
  eval = {};
  struct Workspace {
    struct DecodedSlot {
      bool valid = false;
      selection_anchor::Record record;
    };
    DecodedSlot slots[2];
    ActiveMapSelection candidate;
    ReadyStreamMap ready;
    std::string observedSelection;
    std::string notedTarget;
  };
  const auto w = makeActivationWorkspace<Workspace>();
  uint64_t observedSequence = 0, own = 0, foreign = 0;
  bool anotherBoard = false;

  // Pass 1: validate both anchor envelopes, schema, foreign-device authority,
  // and same-sequence conflicts before reading target map payloads.
  for (unsigned slot = 0; slot < 2; ++slot) {
    const auto path = joinPath(storageRoot_,
                               "/VECTMAP/.selection-anchor-" + std::to_string(slot));
    std::string bytes;
    const auto read = readBoundedText(path, bytes, selection_anchor::kMaximumBytes);
    if (read == TextRead::Missing) continue;
    eval.present = true;
    if (read != TextRead::Complete) {
      eval.status = fail("selection_anchor_read",
                         "selection anchor is oversized or unreadable");
      return;
    }
    selection_anchor::Record record;
    const auto decoded = selection_anchor::decode(bytes, record);
    if (decoded == selection_anchor::Decode::Unsupported) {
      eval.status = fail("selection_anchor_schema",
                         "selection anchor requires newer firmware");
      return;
    }
    if (decoded != selection_anchor::Decode::Valid) continue;
    // Another board's anchor is never restored here. It only shows whether
    // this board's own anchor is still the newest evidence on the card.
    if (!record.device.empty() && record.device != operationDeviceID_) {
      anotherBoard = true;
      foreign = std::max(foreign, record.sequence);
      continue;
    }
    own = std::max(own, record.sequence);
    if (record.sequence == observedSequence &&
        record.selection != w->observedSelection) {
      eval.status = fail("selection_anchor_conflict",
                         "same-sequence selection anchors disagree");
      return;
    }
    observedSequence = record.sequence;
    w->observedSelection = record.selection;
    w->slots[slot].valid = true;
    w->slots[slot].record = std::move(record);
  }
  if (anotherBoard && foreign >= own) {
    eval.status = fail("selection_anchor_device",
                       "selection anchor belongs to another device");
    return;
  }

  // Pass 2: verify target map identity and payload for own valid slots.
  bool hasNotedTarget = false;
  for (unsigned slot = 0; slot < 2; ++slot) {
    if (!w->slots[slot].valid) continue;
    const auto &record = w->slots[slot].record;
    auto &candidate = w->candidate;
    if (!parseActiveMapText(record.selection, candidate).ok) continue;
    if (!eval.hasNewestOwnSelection ||
        record.sequence >= eval.ownHighestSequence) {
      eval.ownHighestSequence = record.sequence;
      eval.newestOwnSelection = candidate;
      eval.hasNewestOwnSelection = true;
    }
    std::string failedRoot;
    const auto verified =
        checkAnchorSelection(candidate, AnchorPayload::Contents, &failedRoot);
    if (verified == RootCheck::IoError) {
      const std::string &targetKey =
          failedRoot.empty() ? candidate.root : failedRoot;
      const bool alreadyNoted = hasNotedTarget && w->notedTarget == targetKey;
      const bool sustained = alreadyNoted
          ? isSustainedReadFailure(ReadFailureKind::AnchorTarget, targetKey)
          : noteSustainedReadFailure(ReadFailureKind::AnchorTarget, targetKey,
                                     lastReadError);
      if (!alreadyNoted) {
        w->notedTarget = targetKey;
        hasNotedTarget = true;
      }
      if (!sustained) {
        eval.status = fail("selection_anchor_read",
                           "selection anchor target could not be read");
        return;
      }
      continue;
    }
    if (verified != RootCheck::Ready) {
      // Validation stops at the first invalid root. A damaged slot can
      // name the other slot's map without ever having read it.
      clearSustainedReadFailure(ReadFailureKind::AnchorTarget, candidate.root);
      if (!failedRoot.empty() && failedRoot == candidate.previousRoot)
        clearSustainedReadFailure(ReadFailureKind::AnchorTarget,
                                  candidate.previousRoot);
      continue;
    }
    auto &ready = w->ready;
    const auto readyStatus = readReadyStreamMap(candidate.sessionId, ready);
    if (!readyStatus.ok) {
      if (readyStatus.code == "stream_ready_read") {
        const std::string &targetKey = candidate.root;
        const bool alreadyNoted = hasNotedTarget && w->notedTarget == targetKey;
        const bool sustained = alreadyNoted
            ? isSustainedReadFailure(ReadFailureKind::AnchorTarget, targetKey)
            : noteSustainedReadFailure(ReadFailureKind::AnchorTarget, targetKey,
                                       lastReadError);
        if (!alreadyNoted) {
          w->notedTarget = targetKey;
          hasNotedTarget = true;
        }
        if (!sustained) {
          eval.status = fail("selection_anchor_read",
                             "selection anchor target could not be read");
          return;
        }
      }
      continue;
    }
    clearSustainedReadFailure(ReadFailureKind::AnchorTarget, candidate.root);
    if (!candidate.previousRoot.empty())
      clearSustainedReadFailure(ReadFailureKind::AnchorTarget,
                                candidate.previousRoot);
    if (ready.operationID != record.operation) continue;
    if (record.sequence == eval.verifiedHighestSequence &&
        record.selection != eval.verifiedSelectionText) {
      eval.status = fail("selection_anchor_conflict",
                         "same-sequence selection anchors disagree");
      return;
    }
    if (record.sequence > eval.verifiedHighestSequence) {
      eval.verifiedHighestSequence = record.sequence;
      eval.verifiedSelectionText = record.selection;
    }
  }
  // Anchors whose maps are all damaged or persistently unreadable restore
  // nothing, but they must not keep the rider from installing or selecting
  // another map. They stay on the card: a later start tries them again, and
  // later selections replace them.
  if (eval.verifiedHighestSequence == 0) {
    eval.status = eval.present
        ? InstallStatus{true, "selection_anchor_unusable",
                        "no recorded map can be restored"}
        : InstallStatus{true, "selection_anchor_none", ""};
    return;
  }
  eval.status = {true, "selection_anchor_ready", ""};
}

InstallStatus MapTransferInstaller::commitSelectionAnchor(
    const std::string &selectedText) const {
  const auto activePath = joinPath(storageRoot_, kActiveMapFile);
  if (!writeTextFileAtomic(activePath, selectedText))
    return fail("selection_anchor_write",
                "predecessor selection recovery must retry");
  std::string readback;
  if (!readTextFile(activePath, readback, kActiveMapBytes) ||
      readback != selectedText)
    return fail("selection_anchor_readback",
                "predecessor selection readback must retry");
  // This is availability recovery only. It issues no commit grant, renderer
  // acknowledgement, terminal receipt, or new-operation installed result.
  return {true, "recovered_anchor",
          "restored exact verified predecessor selection"};
}

InstallStatus MapTransferInstaller::recoverSelectionAnchor() const {
  const auto eval = makeActivationWorkspace<AnchorEvaluation>();
  evaluateSelectionAnchors(*eval);
  if (!eval->status.ok || eval->verifiedHighestSequence == 0)
    return eval->status;
  return commitSelectionAnchor(eval->verifiedSelectionText);
}

bool MapTransferInstaller::writeActiveMap(
    const ActiveMapSelection &selection) const {
  if (!safeMapId(selection.mapId) || !safeActiveRoot(selection.root) ||
      (!selection.sessionId.empty() && !safeId(selection.sessionId)) ||
      !targetMetadataValid(selection.target) ||
      (!selection.previousRoot.empty() &&
       (!safeActiveRoot(selection.previousRoot) ||
        !safeMapId(selection.previousMapId) ||
        (!selection.previousSessionId.empty() &&
         !safeId(selection.previousSessionId)) ||
        (selection.previousManifestReceipt.empty() !=
         selection.previousSignedManifestReceipt.empty()) ||
         (!selection.previousManifestReceipt.empty() &&
          (!isHexSha256(selection.previousManifestReceipt) ||
          !isHexSha256(selection.previousSignedManifestReceipt))) ||
        !targetMetadataValid(selection.previousTarget))) ||
      (selection.previousRoot.empty() &&
       (!selection.previousMapId.empty() ||
        !selection.previousSessionId.empty() ||
        !targetMetadataEmpty(selection.previousTarget) ||
        !selection.previousManifestReceipt.empty() ||
        !selection.previousSignedManifestReceipt.empty())) ||
      (selection.manifestReceipt.empty() !=
       selection.signedManifestReceipt.empty()) ||
      (!selection.manifestReceipt.empty() &&
       (!isHexSha256(selection.manifestReceipt) ||
        !isHexSha256(selection.signedManifestReceipt)))) {
    noteStorageWriteFailure("pointer_validate", 0);
    return false;
  }
  // Predecessor validation/rehashing must finish before canonical serialization
  // and readback reserve their frames. The anchor still precedes pointer writes.
  std::string anchorStamp;
  if (!persistPredecessorAnchor(selection, anchorStamp)) {
    noteStorageWriteFailure("pointer_anchor", 0);
    return false;
  }
  return writeCanonicalActiveMap(selection, anchorStamp);
}

bool MapTransferInstaller::writeCanonicalActiveMap(
    const ActiveMapSelection &selection, const std::string &anchorStamp) const {
  std::string json = activeMapText(selection, anchorStamp);
  if (!anchorStamp.empty() && json.size() > kActiveMapBytes)
    json = activeMapText(selection);
  if (json.size() > kActiveMapBytes) {
    noteStorageWriteFailure("pointer_size", 0);
    return false;
  }
  if (!writeTextFileAtomic(joinPath(storageRoot_, kActiveMapFile), json)) {
    noteStorageWriteFailure("pointer_write", 0);
    return false;
  }
  ActiveMapSelection readback;
  const InstallStatus status = readActiveMap(readback);
  const bool matches = status.ok && readback.mapId == selection.mapId &&
         readback.sessionId == selection.sessionId &&
         readback.root == selection.root &&
         targetMetadataMatches(readback.target, selection.target) &&
         readback.previousMapId == selection.previousMapId &&
         readback.previousSessionId == selection.previousSessionId &&
         readback.previousRoot == selection.previousRoot &&
         targetMetadataMatches(readback.previousTarget,
                               selection.previousTarget) &&
         readback.manifestReceipt == selection.manifestReceipt &&
         readback.signedManifestReceipt == selection.signedManifestReceipt &&
         readback.previousManifestReceipt ==
             selection.previousManifestReceipt &&
         readback.previousSignedManifestReceipt ==
             selection.previousSignedManifestReceipt;
  if (!matches) noteStorageWriteFailure("pointer_readback", 0);
  return matches;
}

MapTransferInstaller::RootCheck
MapTransferInstaller::checkActiveRoot(const std::string &root,
                                      const std::string *observedDigest) const {
  if (!safeActiveRoot(root))
    return RootCheck::MissingOrInvalid;
  const std::string path = joinPath(storageRoot_, root);
  const auto dir = probePath(path, true);
  if (dir == PathProbe::IoError)
    return RootCheck::IoError;
  if (dir != PathProbe::Present)
    return RootCheck::MissingOrInvalid;
  if (root == "/VECTMAP")
    return RootCheck::Ready;
  const auto installing = probeMarker(path, root_state::Marker::Installing);
  const auto opReady = probeMarker(path, root_state::Marker::OperationReady);
  const auto legacyReady = probeMarker(path, root_state::Marker::Ready);
  if (installing == MarkerProbe::IoError || opReady == MarkerProbe::IoError ||
      legacyReady == MarkerProbe::IoError)
    return RootCheck::IoError;
  const bool finished =
      opReady == MarkerProbe::Present || legacyReady == MarkerProbe::Present;
  if (installing == MarkerProbe::Present && !finished)
    return RootCheck::MissingOrInvalid;
  if (finished) {
    const std::string prefix = "/VECTMAP/.maps/";
    ReadyStreamMap ready;
    const auto status = readStreamMapMetadata(root.substr(prefix.size()), ready,
                                              false, nullptr, observedDigest);
    if (status.ok)
      return RootCheck::Ready;
    return status.code == "stream_ready_read" ? RootCheck::IoError
                                              : RootCheck::MissingOrInvalid;
  }
  // Protocol-v1 roots predate `.ready`; their transaction path retains its
  // existing compatibility validation.
  return RootCheck::Ready;
}

bool MapTransferInstaller::activeRootExists(const std::string &root) const {
  return checkActiveRoot(root) == RootCheck::Ready;
}

MapTransferInstaller::RootCheck MapTransferInstaller::checkRecoveryPredecessor(
    const std::string &root, const std::string &mapId,
    const std::string &receipt, const std::string &signedReceipt,
    bool &persistentReadError, bool allowSustainedRollback) const {
  RootCheck status;
  if (persistentReadError && !receipt.empty() && !signedReceipt.empty()) {
    // When abandoning the selected map, verify the actual fallback bytes,
    // including the damage marker. Matching metadata alone is insufficient.
    const auto previous = makeActivationWorkspace<ActiveMapSelection>();
    previous->root = root;
    previous->mapId = mapId;
    previous->manifestReceipt = receipt;
    previous->signedManifestReceipt = signedReceipt;
    status = checkAnchorSelection(*previous, AnchorPayload::Contents);
  } else {
    status = checkRollbackRoot(root, mapId, receipt, signedReceipt);
  }
  // The predecessor can be unreadable even when the new map is definitively
  // missing or corrupt. Only an unresolved operation forbids giving up on it.
  if (status != RootCheck::IoError || !allowSustainedRollback) {
    clearSustainedReadFailure(ReadFailureKind::RollbackRoot, root);
    return status;
  }
  if (!noteSustainedReadFailure(ReadFailureKind::RollbackRoot, root, lastReadError))
    return RootCheck::IoError;
  // Preserve the selection or journal before abandoning either unreadable root.
  persistentReadError = true;
  return RootCheck::MissingOrInvalid;
}

MapTransferInstaller::RootCheck MapTransferInstaller::checkRollbackRoot(
    const std::string &root, const std::string &mapId,
    const std::string &manifestReceipt,
    const std::string &signedManifestReceipt) const {
  const auto active = checkActiveRoot(root);
  if (active != RootCheck::Ready)
    return active;
  if (manifestReceipt.empty() && signedManifestReceipt.empty())
    return RootCheck::Ready;
  const std::string prefix = "/VECTMAP/.maps/";
  if (!startsWith(root, prefix))
    return RootCheck::MissingOrInvalid;
  ReadyStreamMap ready;
  const auto status = readReadyStreamMap(root.substr(prefix.size()), ready);
  if (!status.ok)
    return status.code == "stream_ready_read" ? RootCheck::IoError
                                              : RootCheck::MissingOrInvalid;
  return (ready.mapId == mapId && ready.manifestReceipt == manifestReceipt &&
          ready.signedManifestReceipt == signedManifestReceipt)
             ? RootCheck::Ready
             : RootCheck::MissingOrInvalid;
}

bool MapTransferInstaller::rollbackRootMatches(
    const std::string &root, const std::string &mapId,
    const std::string &manifestReceipt,
    const std::string &signedManifestReceipt) const {
  return checkRollbackRoot(root, mapId, manifestReceipt, signedManifestReceipt) ==
         RootCheck::Ready;
}

MapTransferInstaller::PathProbe
MapTransferInstaller::probePath(const std::string &path, bool wantDir,
                                struct stat *out) const {
  struct stat st{};
  if (statStoragePath(path.c_str(), &st) != 0) {
    const int err = errno;
    if (err == ENOENT)
      return PathProbe::Missing;
    lastReadError = err != 0 ? err : EIO;
    return PathProbe::IoError;
  }
  if (out)
    *out = st;
  const bool matches = wantDir ? S_ISDIR(st.st_mode) : S_ISREG(st.st_mode);
  return matches ? PathProbe::Present : PathProbe::WrongType;
}

MapTransferInstaller::MarkerProbe
MapTransferInstaller::probeMarker(const std::string &root,
                                  root_state::Marker marker) const {
  const std::string path = root_state::markerPath(root, marker);
  const auto primary = probePath(path, false);
  if (primary == PathProbe::Present)
    return MarkerProbe::Present;
  if (primary == PathProbe::IoError)
    return MarkerProbe::IoError;
  if (!root_state::backupCounts(marker))
    return MarkerProbe::Missing;
  const auto backup = probePath(path + ".bak", false);
  if (backup == PathProbe::Present)
    return MarkerProbe::Present;
  if (backup == PathProbe::IoError)
    return MarkerProbe::IoError;
  return MarkerProbe::Missing;
}

bool MapTransferInstaller::selectionFileMissing(const std::string &path) const {
  struct stat info{};
  return statStoragePath(path.c_str(), &info) != 0 && errno == ENOENT;
}

MapTransferInstaller::TextRead
MapTransferInstaller::readBoundedText(const std::string &path,
                                      std::string &text,
                                      size_t maxBytes) const {
  struct stat info{};
  if (statStoragePath(path.c_str(), &info) != 0) {
    const int err = errno;
    if (err == ENOENT)
      return TextRead::Missing;
    lastReadError = err != 0 ? err : EIO;
    return TextRead::Error;
  }
  if (!S_ISREG(info.st_mode) || info.st_size < 0) {
    lastReadError = S_ISDIR(info.st_mode) ? EISDIR : EIO;
    return TextRead::Error;
  }
  if (static_cast<uint64_t>(info.st_size) > maxBytes)
    return TextRead::Oversized;
  errno = 0;
  MapReadFile input(path);
  if (!input) {
    lastReadError = errno != 0 ? errno : EIO;
    return TextRead::Error;
  }
  if (!input.readAll(text, static_cast<size_t>(info.st_size))) {
    lastReadError = errno != 0 ? errno : EIO;
    return TextRead::Error;
  }
  return TextRead::Complete;
}

bool MapTransferInstaller::fileExists(const std::string &path) const {
  return probePath(path, false) == PathProbe::Present;
}

bool MapTransferInstaller::dirExists(const std::string &path) const {
  return probePath(path, true) == PathProbe::Present;
}

bool MapTransferInstaller::fileSize(const std::string &path,
                                    uint64_t &size) const {
  struct stat st{};
  if (probePath(path, false, &st) != PathProbe::Present)
    return false;
  size = static_cast<uint64_t>(st.st_size);
  return true;
}

MapTransferInstaller::FileHash
MapTransferInstaller::hashFileSha256(const std::string &path, std::string &hex,
                                     HashSource source) const {
  struct Workspace {
    Sha256Hasher sha;
    std::array<uint8_t, 1024> buffer;
  };
  const auto workspace = makeActivationWorkspace<Workspace>();
  errno = 0;
  FileHandle input(path.c_str(), O_RDONLY);
  if (!input) {
    const int err = errno;
    if (err == ENOENT)
      return FileHash::Missing;
    lastReadError = err != 0 ? err : EIO;
    return FileHash::IoError;
  }
  auto &sha = workspace->sha;
  auto &buffer = workspace->buffer;
  size_t progressBytes = 0;
  ssize_t count = 0;
  const size_t request = source == HashSource::Metadata
                             ? kMapMetadataChunkBytes : buffer.size();
  while ((count = descriptor_file::readSome(input.get(), buffer.data(), request)) > 0) {
    sha.update(buffer.data(), count);
    progressBytes += count;
    if (storageProgressCallback_ != nullptr && progressBytes >= 64U * 1024U) {
      storageProgressCallback_(storageProgressContext_);
      progressBytes = 0;
    }
  }
  if (count < 0) {
    lastReadError = errno != 0 ? errno : EIO;
    return FileHash::IoError;
  }
  if (storageProgressCallback_ != nullptr && progressBytes != 0)
    storageProgressCallback_(storageProgressContext_);
  hex = sha.finalHex();
  return FileHash::Ok;
}

bool MapTransferInstaller::fileSha256Hex(const std::string &path,
                                         std::string &hex, HashSource source) const {
  return hashFileSha256(path, hex, source) == FileHash::Ok;
}

void MapTransferInstaller::noteStorageWriteFailure(const char *step,
                                                   int error) const {
  if (storageWriteFailure_.first == nullptr) {
    storageWriteFailure_.first = step;
    storageWriteFailure_.firstError = error;
  }
  storageWriteFailure_.last = step;
}

bool MapTransferInstaller::writeTextFile(const std::string &path,
                                         const std::string &text) const {
  if (!mkdirs(dirnameOf(path))) {
    noteStorageWriteFailure("file_mkdirs", errno);
    return false;
  }
  storageMutationBoundary("open_truncate", path, false);
  FileHandle output(path.c_str(), O_WRONLY | O_CREAT | O_TRUNC);
  storageMutationBoundary("open_truncate", path, true);
  if (!output) {
    noteStorageWriteFailure("file_open", errno);
    return false;
  }
  storageMutationBoundary("write", path, false);
  // A full FAT volume can accept zero bytes without failing the call.
  errno = 0;
  const bool written = forEachMapMetadataChunk(text.size(), [&](size_t offset, size_t count) {
    return descriptor_file::writeAll(output.get(), text.data() + offset, count);
  });
  storageMutationBoundary("write", path, true);
  storageMutationBoundary("flush", path, false);
  // Raw writes have no userspace buffer; retain the mutation boundary
  // used by recovery fault tests, then require the explicit fsync below.
  const bool flushed = true;
  storageMutationBoundary("flush", path, true);
  if (!written || !flushed) {
    noteStorageWriteFailure("file_write", errno);
    return false;
  }
  storageMutationBoundary("fsync", path, false);
  const bool synced = ::fsync(output.get()) == 0;
  storageMutationBoundary("fsync", path, true);
  if (!synced) {
    noteStorageWriteFailure("file_fsync", errno);
    return false;
  }
  storageMutationBoundary("close", path, false);
  const bool closed = output.close() == 0;
  storageMutationBoundary("close", path, true);
  if (!closed) {
    noteStorageWriteFailure("file_close", errno);
    return false;
  }
  // SDK success alone is not enough to publish boot-eligible metadata. Detect
  // silent/partial writes (including a zeroed stdio-sized prefix) while the
  // previous primary/backup is still intact. This is not SD power-loss proof.
  std::string digest;
  if (!fileSha256Hex(path, digest, HashSource::Metadata)) {
    noteStorageWriteFailure("file_verify", errno);
    return false;
  }
  if (digest!=sha256Hex(reinterpret_cast<const uint8_t *>(text.data()),text.size())) {
    noteStorageWriteFailure("file_verify", 0);
    return false;
  }
  return true;
}

bool MapTransferInstaller::writeTextFileAtomic(const std::string &path,
                                               const std::string &text) const {
  const std::string temporaryPath = path + ".tmp";
  const std::string backupPath = path + ".bak";
  removeTree(temporaryPath);
  if (!writeTextFile(temporaryPath, text)) {
    noteStorageWriteFailure("atomic_temporary", 0);
    // Unpublished bytes never describe committed state; leave none behind.
    removeTree(temporaryPath);
    return false;
  }

  // Keep the old primary until the temporary bytes are synced and verified,
  // then keep its backup until publication is read back. This also works on
  // FAT implementations that cannot replace an existing destination.
  const auto expected=sha256Hex(reinterpret_cast<const uint8_t *>(text.data()),text.size());
  const auto primaryProbe = probePath(path, false);
  if (primaryProbe == PathProbe::IoError) {
    noteStorageWriteFailure("atomic_primary_stat", errno);
    removeTree(temporaryPath);
    return false;
  }
  const bool hadPrevious = primaryProbe == PathProbe::Present;
  const auto backupProbe = probePath(backupPath, false);
  if (backupProbe == PathProbe::IoError) {
    noteStorageWriteFailure("atomic_backup_stat", errno);
    removeTree(temporaryPath);
    return false;
  }
  bool preserveBackup = backupProbe == PathProbe::Present;
  std::string digest;
  if (hadPrevious && preserveBackup) {
    const auto backupHash = hashFileSha256(backupPath, digest, HashSource::Metadata);
    if (backupHash == FileHash::IoError) {
      noteStorageWriteFailure("atomic_backup_hash", errno);
      removeTree(temporaryPath);
      return false;
    }
    if (backupHash != FileHash::Ok || digest != expected) {
      // Both survive only after an interrupted publication, whose primary is the
      // newer version. Drop the stale backup; refusing here would fail every
      // later write of this file.
      if (!removeTree(backupPath)) {
        noteStorageWriteFailure("atomic_stale_backup", errno);
        removeTree(temporaryPath);
        return false;
      }
      preserveBackup = false;
    }
  }
  if (hadPrevious && (preserveBackup ? !removeTree(path) :
      renameStoragePath(path.c_str(), backupPath.c_str()) != 0)) {
    noteStorageWriteFailure(preserveBackup ? "atomic_primary_remove" : "atomic_primary_backup",
                            errno);
    removeTree(temporaryPath);
    return false;
  }
  if (renameStoragePath(temporaryPath.c_str(), path.c_str()) != 0) {
    noteStorageWriteFailure("atomic_publish", errno);
    if (hadPrevious && !preserveBackup)
      renameStoragePath(backupPath.c_str(), path.c_str());
    removeTree(temporaryPath);
    return false;
  }
  const bool hashed = fileSha256Hex(path, digest, HashSource::Metadata);
  if (!hashed || digest!=expected) {
    noteStorageWriteFailure("atomic_verify", hashed ? 0 : errno);
    // Put back the version this call replaced rather than leaving a corrupt
    // publication beside it. Without one, the file returns to absent.
    if (removeTree(path) && hadPrevious && fileExists(backupPath))
      renameStoragePath(backupPath.c_str(), path.c_str());
    return false;
  }
  if (!removeTree(backupPath)) {
    noteStorageWriteFailure("atomic_backup_remove", errno);
    return false;
  }
  return true;
}

bool MapTransferInstaller::readTextFile(const std::string &path,
                                        std::string &text,
                                        size_t maxBytes) const {
  return readBoundedText(path, text, maxBytes) == TextRead::Complete;
}

} // namespace map_transfer
