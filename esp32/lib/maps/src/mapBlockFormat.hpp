#pragma once

#include <array>
#include <cstddef>
#include <cstdint>
#include <optional>
#include <string>
#include "mapBuildingFormat.hpp"
#include "mapContourFormat.hpp"

namespace map_block_format {

constexpr size_t kMaximumBlockBytes = 2U * 1024U * 1024U;
constexpr uint32_t kMaximumFeatures = 16384;
constexpr uint32_t kMaximumPoints = 262144;
// The renderer expands every polygon bbox into a 16x16 spatial grid. Bound
// that decoded index separately from encoded feature/point counts so a small
// block cannot amplify into all available PSRAM.
constexpr uint32_t kMaximumPolygonGridEntries = 262144;
constexpr uint32_t kMaximumLabelStrings = 4096;
constexpr uint32_t kMaximumLabelStringBytes = 256U * 1024U;
constexpr uint32_t kMaximumLabelRuns = 12288;
constexpr uint32_t kMaximumRoadLabels = 8192;
constexpr uint32_t kMaximumLabelCandidates = 16384;
constexpr uint8_t kMaximumLabelVariants = 8;
constexpr uint8_t kMaximumGlyphsPerRun = 192;
constexpr uint32_t kMaximumBuildings = 12288;
constexpr uint32_t kMaximumDenseFmb4Buildings = 20480;
constexpr uint32_t kMaximumBuildingPoints = 131072;
constexpr uint32_t kMaximumDenseFmb4BuildingPoints = 147456;
// Expanded tiles travel only through the development map signing channel.
#if defined(MAP_STREAM_DEVELOPMENT_TRUST) && MAP_STREAM_DEVELOPMENT_TRUST
constexpr bool kDenseFmb4BuildingsEnabled = true;
#else
constexpr bool kDenseFmb4BuildingsEnabled = false;
#endif
constexpr uint32_t kMaximumPois = 16384;

// Performs the same structural walk as the renderer without allocating or
// dereferencing beyond the supplied bytes. Only renderer-supported binary map
// versions are accepted and every byte must belong to a complete record.
bool validate(const uint8_t *data, size_t size);

enum class SectionType : uint8_t {
  Strings = 1,
  ShapedRuns,
  RoadLabels,
  Buildings,
  Contours,
  Pois
};

struct Section {
  uint32_t offset = 0;
  uint32_t length = 0;
};

class StreamValidator;

// Borrows the sections of one valid FMB block. Their owner must keep the bytes
// alive and unchanged until every decoder using the view has returned.
class ValidatedBlock {
public:
  static std::optional<ValidatedBlock> parse(const uint8_t *data, size_t size,
                                             bool (*cancelled)() = nullptr,
                                             bool *wasCancelled = nullptr);
  // The view of a block read as a stream (mapBlockStream.hpp). `sections` is
  // the file from its first section to its end with the building section left
  // out, which this view reports as absent. Empty unless the whole file passed
  // `validator`.
  static std::optional<ValidatedBlock>
  withoutBuildings(const StreamValidator &validator, const uint8_t *sections);
  uint8_t version() const { return version_; }
  uint16_t polylineCount() const { return polylineCount_; }
  // Position in the file. A zero length denotes a section absent in this
  // format version.
  Section section(SectionType type) const;
  // First byte of a present section, nullptr for an absent one.
  const uint8_t *bytes(SectionType type) const;

private:
  static constexpr size_t kSections = 6;
  ValidatedBlock() = default;
  uint8_t version_ = 0;
  uint16_t polylineCount_ = 0;
  Section sections_[kSections] = {};
  const uint8_t *bytes_[kSections] = {};
};

// The label facts of one block that a check against its font needs, gathered
// while the block streams past. The run table is what proves that a label
// variant names runs of its own text and size; it has the format's fixed limit.
struct LabelReferences {
  uint32_t profileFingerprint = 0;
  uint16_t highestGlyphId = 0;
  uint8_t highestLanguageId = 0;
  std::array<uint16_t, kMaximumLabelRuns> runs{};

  // Readies the table for another block. The runs stay: a block fills every
  // entry its labels may name before they name it.
  void reset() {
    profileFingerprint = 0;
    highestGlyphId = 0;
    highestLanguageId = 0;
  }
  static constexpr uint16_t run(uint16_t stringId, uint8_t sizeId) {
    return static_cast<uint16_t>((stringId << 2U) | sizeId);
  }
  bool resolve(uint16_t fontGlyphCount, uint8_t fontLanguageCount) const {
    return highestGlyphId <= fontGlyphCount &&
           highestLanguageId <= fontLanguageCount;
  }
};
static_assert(((kMaximumLabelStrings << 2U) | 3U) <= UINT16_MAX,
              "a run entry must hold every string and size");

class StreamValidator {
public:
  // With `references`, the walk also fills them and refuses a label variant
  // whose runs belong to another text or size, as map_label_block::decode does.
  explicit StreamValidator(const std::string &path,
                           LabelReferences *references = nullptr);
  bool feed(const uint8_t *data, size_t size);
  bool finish();
  bool failed() const { return failed_; }
  // Offset of the section directory; 0 until all geometry was seen, and in
  // versions without sections.
  size_t extensionStart() const { return v3DirectoryStart_; }
  // Zero length until the whole directory was accepted.
  Section section(SectionType type) const;
  // Totals of the sections, complete once finish() accepted the file.
  uint8_t version() const { return binaryVersion_; }
  const map_building_format::Validator &buildings() const { return buildingValidator_; }
  const map_contour_format::Validator &contours() const { return contourValidator_; }
  const std::array<uint16_t, 5> &poiCategories() const { return poiCategories_; }

private:
  friend class ValidatedBlock;
  enum class Format { Invalid, Binary, Ascii };
  enum class BinaryState {
    Header,
    PolygonCount,
    PolygonFixed,
    PolygonPointCount,
    PolygonPoints,
    PolylineCount,
    PolylineFixed,
    PolylinePointCount,
    PolylinePoints,
    V3DirectoryHeader,
    V3DirectoryEntries,
    V3Sections,
    Complete,
  };
  enum class V3ParseState {
    None,
    StringCount,
    StringLength,
    StringBytes,
    RunCount,
    RunHeader,
    RunGlyph,
    LabelHeader,
    LabelFixed,
    LabelVariant,
    LabelCandidate,
    PoiHeader,
    PoiRecord,
    Complete,
  };
  enum class AsciiState {
    PolygonHeader,
    PolygonColor,
    PolygonZoom,
    PolygonTypeOrBbox,
    PolygonBbox,
    PolygonCoords,
    PolylineHeader,
    PolylineColor,
    PolylineWidth,
    PolylineZoom,
    PolylineTypeOrBbox,
    PolylineBbox,
    PolylineCoords,
    Complete,
  };
  enum class CoordinateState { Prefix, XStart, XDigits, YStart, YDigits };

  Format format_ = Format::Invalid;
  bool failed_ = false;
  BinaryState binaryState_ = BinaryState::Header;
  uint8_t binaryVersion_ = 0;
  uint8_t small_[4] = {};
  size_t smallSize_ = 0;
  uint8_t binaryFixed_[13] = {};
  size_t binaryFixedSize_ = 0;
  size_t binaryRemaining_ = 0;
  uint32_t recordsRemaining_ = 0;
  size_t bytesSeen_ = 0;
  uint32_t featuresSeen_ = 0;
  uint32_t pointsSeen_ = 0;
  uint32_t polygonGridEntries_ = 0;
  uint16_t binaryPolylineCount_ = 0;
  size_t binaryBytesProcessed_ = 0;
  struct V3Section {
    uint8_t type = 0;
    uint8_t flags = 0;
    uint32_t offset = 0;
    uint32_t length = 0;
    uint32_t crc32 = 0;
  };
  V3Section v3Sections_[6] = {};
  map_building_format::Validator buildingValidator_;
  map_contour_format::Validator contourValidator_;
  LabelReferences *references_ = nullptr;
  uint8_t v3Directory_[16] = {};
  size_t v3DirectorySize_ = 0;
  uint8_t v3SectionCount_ = 0;
  uint8_t v3DirectoryEntriesSeen_ = 0;
  size_t v3DirectoryStart_ = 0;
  uint8_t v3CurrentSection_ = 0;
  uint32_t v3SectionBytesSeen_ = 0;
  uint32_t v3SectionCrc_ = 0xFFFFFFFFU;
  V3ParseState v3ParseState_ = V3ParseState::None;
  uint8_t v3Record_[18] = {};
  size_t v3RecordSize_ = 0;
  uint32_t v3RecordsRemaining_ = 0;
  uint32_t v3ItemsRemaining_ = 0;
  uint32_t v3LabelCandidatesSeen_ = 0;
  uint32_t v3StringBytesSeen_ = 0;
  uint16_t v3StringCount_ = 0;
  uint16_t v3RunCount_ = 0;
  uint8_t v3VariantsRemaining_ = 0;
  uint8_t v3CandidatesRemaining_ = 0;
  uint8_t v3Utf8Remaining_ = 0;
  uint32_t v3Utf8Codepoint_ = 0;
  uint32_t v3Utf8Minimum_ = 0;
  uint32_t v6DeclaredCategoryMask_ = 0;
  std::array<uint16_t, 5> poiCategories_{};
  bool v6HasPreviousPoi_ = false;
  int16_t v6PreviousPoiX_ = 0;
  int16_t v6PreviousPoiY_ = 0;
  uint8_t v6PreviousPoiCategory_ = 0;
  uint8_t v6PreviousPoiRank_ = 0;
  uint8_t v6PreviousPoiMaximumZoom_ = 0;
  AsciiState asciiState_ = AsciiState::PolygonHeader;
  std::string line_;
  CoordinateState coordinateState_ = CoordinateState::Prefix;
  size_t coordinatePrefix_ = 0;
  int32_t coordinateValue_ = 0;
  int coordinateSign_ = 1;
  bool coordinateHasDigit_ = false;
  bool coordinateLineHasPair_ = false;

  bool feedBinary(uint8_t byte);
  bool beginV3Extensions();
  bool feedV3Directory(uint8_t byte);
  size_t feedV3Section(const uint8_t *data, size_t available);
  bool beginV3Section(uint8_t sectionIndex);
  bool feedV3SectionRecord(uint8_t byte);
  bool finishV3Section();
  bool feedV3Utf8(uint8_t byte);
  bool feedAscii(uint8_t byte);
  bool finishAsciiLine();
  bool feedCoordinate(uint8_t byte);
  void beginBinaryFixed(BinaryState state, size_t bytes);
  void beginCoordinateLine();
  bool addPolygonGridEntries(int16_t minX, int16_t minY, int16_t maxX,
                             int16_t maxY);
};

} // namespace map_block_format
