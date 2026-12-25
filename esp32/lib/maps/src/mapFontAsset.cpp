#include "mapFontAsset.hpp"
#include "../../utils/src/descriptor_file.hpp"

#include <algorithm>
#include <array>
#include <cerrno>
#include <cstdlib>
#include <cstring>
#include <limits>
#include <memory>
#include <sys/stat.h>

#if defined(ARDUINO) && defined(BOARD_HAS_PSRAM)
#include <esp_heap_caps.h>
#endif

namespace map_font_asset {
namespace {

uint16_t le16(const uint8_t *bytes) {
  return static_cast<uint16_t>(bytes[0]) |
         (static_cast<uint16_t>(bytes[1]) << 8U);
}

int16_t sle16(const uint8_t *bytes) {
  return static_cast<int16_t>(le16(bytes));
}

uint32_t le32(const uint8_t *bytes) {
  return static_cast<uint32_t>(bytes[0]) |
         (static_cast<uint32_t>(bytes[1]) << 8U) |
         (static_cast<uint32_t>(bytes[2]) << 16U) |
         (static_cast<uint32_t>(bytes[3]) << 24U);
}

bool readExact(int file, void *buffer, size_t size) {
  return descriptor_file::readExact(file, buffer, size);
}

constexpr size_t kValidationBufferBytes = 16U * 1024U;
constexpr size_t kGlyphRecordBytes = 32U;
static_assert(kValidationBufferBytes % kGlyphRecordBytes == 0,
              "glyph record batches must fill the validation buffer exactly");

uint8_t *allocateValidationBuffer() {
#if defined(ARDUINO) && defined(BOARD_HAS_PSRAM)
  return static_cast<uint8_t *>(heap_caps_malloc(
      kValidationBufferBytes, MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT));
#else
  return static_cast<uint8_t *>(std::malloc(kValidationBufferBytes));
#endif
}

void freeValidationBuffer(uint8_t *buffer) {
  if (buffer == nullptr)
    return;
#if defined(ARDUINO) && defined(BOARD_HAS_PSRAM)
  heap_caps_free(buffer);
#else
  std::free(buffer);
#endif
}

// Opens and validates a font file; the descriptor is left at its end.
descriptor_file::File openValidated(const std::string &path, uint8_t *buffer,
                                    size_t bufferBytes,
                                    map_font_asset_format::StreamValidator &validator) {
  struct stat metadata = {};
  if (::stat(path.c_str(), &metadata) != 0 || !S_ISREG(metadata.st_mode) ||
      metadata.st_size < 32 ||
      static_cast<uint64_t>(metadata.st_size) >
          map_font_asset_format::kMaximumFontAssetBytes)
    return {};
  descriptor_file::File file(path.c_str(), O_RDONLY);
  if (!file)
    return {};
  for (;;) {
    const ssize_t bytes = descriptor_file::readSome(file.get(), buffer, bufferBytes);
    if (bytes < 0 || (bytes > 0 && !validator.feed(buffer, static_cast<size_t>(bytes))))
      return {};
    if (bytes == 0)
      break;
  }
  if (!validator.finish())
    return {};
  return file;
}

} // namespace

bool validateFile(const std::string &path, uint8_t *buffer, size_t bufferBytes,
                  map_font_asset_format::StreamValidator &validator) {
  return static_cast<bool>(openValidated(path, buffer, bufferBytes, validator));
}

Asset::~Asset() { close(); }

Asset::Asset(Asset &&other) noexcept { *this = std::move(other); }

Asset &Asset::operator=(Asset &&other) noexcept {
  if (this == &other)
    return *this;
  close();
  file_ = other.file_;
  profileFingerprint_ = other.profileFingerprint_;
  glyphCount_ = other.glyphCount_;
  payloadOffset_ = other.payloadOffset_;
  useCounter_ = other.useCounter_;
  cachedBytes_ = other.cachedBytes_;
  cacheHits_ = other.cacheHits_;
  cacheMisses_ = other.cacheMisses_;
  cacheEvictions_ = other.cacheEvictions_;
  runtimeError_ = other.runtimeError_;
  consecutiveFailures_ = other.consecutiveFailures_;
  runtimeUnhealthy_ = other.runtimeUnhealthy_;
  languages_ = std::move(other.languages_);
  records_ = std::move(other.records_);
  cache_ = std::move(other.cache_);
  other.file_ = -1;
  other.profileFingerprint_ = 0;
  other.glyphCount_ = 0;
  other.payloadOffset_ = 0;
  other.useCounter_ = 0;
  other.cachedBytes_ = 0;
  other.cacheHits_ = 0;
  other.cacheMisses_ = 0;
  other.cacheEvictions_ = 0;
  other.runtimeError_ = RuntimeError::None;
  other.consecutiveFailures_ = 0;
  other.runtimeUnhealthy_ = false;
  return *this;
}

void Asset::close() {
  if (file_ >= 0)
    ::close(file_);
  file_ = -1;
  profileFingerprint_ = 0;
  glyphCount_ = 0;
  payloadOffset_ = 0;
  useCounter_ = 0;
  cachedBytes_ = 0;
  cacheHits_ = 0;
  cacheMisses_ = 0;
  cacheEvictions_ = 0;
  runtimeError_ = RuntimeError::None;
  consecutiveFailures_ = 0;
  runtimeUnhealthy_ = false;
  languages_.clear();
  records_.clear();
  cache_.clear();
}

const std::string &Asset::language(uint8_t index) const {
  static const std::string empty;
  return index < languages_.size() ? languages_[index] : empty;
}

bool Asset::open(const std::string &path) {
  close();
  map_font_asset_format::StreamValidator validator;
  std::unique_ptr<uint8_t, decltype(&freeValidationBuffer)> validationBuffer(
      allocateValidationBuffer(), &freeValidationBuffer);
  if (!validationBuffer)
    return false;
  descriptor_file::File candidate = openValidated(
      path, validationBuffer.get(), kValidationBufferBytes, validator);
  if (!candidate || ::lseek(candidate.get(), 0, SEEK_SET) < 0)
    return false;

  std::array<uint8_t, 32> header{};
  if (!readExact(candidate.get(), header.data(), header.size())) {
    candidate.reset();
    return false;
  }
  const uint8_t languageCount = header[6];
  profileFingerprint_ = le32(header.data() + 8);
  const uint32_t recordCount = le32(header.data() + 12);
  const uint32_t languageBytes = le32(header.data() + 16);
  const uint32_t faceBytes = le32(header.data() + 20);
  const uint32_t indexBytes = le32(header.data() + 24);
  glyphCount_ = static_cast<uint16_t>(recordCount / 3U);

  MapFontVector<uint8_t> languageTable(languageBytes);
  if (!readExact(candidate.get(), languageTable.data(), languageTable.size())) {
    candidate.reset();
    close();
    return false;
  }
  size_t languageOffset = 0;
  languages_.reserve(languageCount);
  for (uint8_t index = 0; index < languageCount; ++index) {
    if (languageOffset >= languageTable.size()) {
      candidate.reset();
      close();
      return false;
    }
    const uint8_t length = languageTable[languageOffset++];
    if (length > languageTable.size() - languageOffset) {
      candidate.reset();
      close();
      return false;
    }
    languages_.emplace_back(
        reinterpret_cast<const char *>(languageTable.data() + languageOffset),
        length);
    languageOffset += length;
  }
  if (languageOffset != languageTable.size() ||
      ::lseek(candidate.get(), static_cast<off_t>(faceBytes), SEEK_CUR) < 0) {
    candidate.reset();
    close();
    return false;
  }

  // The validated index is a contiguous run of 32-byte records. Read it in
  // validation-buffer batches; one descriptor read per record made a large
  // label font cost tens of thousands of FAT calls on every map activation.
  records_.reserve(recordCount);
  for (uint32_t first = 0; first < recordCount;) {
    const uint32_t count = std::min<uint32_t>(
        recordCount - first, kValidationBufferBytes / kGlyphRecordBytes);
    uint8_t *batch = validationBuffer.get();
    if (!readExact(candidate.get(), batch,
                   static_cast<size_t>(count) * kGlyphRecordBytes)) {
      candidate.reset();
      close();
      return false;
    }
    for (uint32_t index = 0; index < count; ++index) {
      const uint8_t *bytes = batch + static_cast<size_t>(index) * kGlyphRecordBytes;
      GlyphRecord record;
      record.glyphId = le16(bytes);
      record.sizeId = bytes[3];
      record.bearingX = sle16(bytes + 4);
      record.bearingY = sle16(bytes + 6);
      record.advance26_6 = sle16(bytes + 8);
      record.width = le16(bytes + 10);
      record.height = le16(bytes + 12);
      record.fillOffset = le32(bytes + 16);
      record.fillLength = le32(bytes + 20);
      record.distanceOffset = le32(bytes + 24);
      record.distanceLength = le32(bytes + 28);
      records_.push_back(record);
    }
    first += count;
  }
  payloadOffset_ = 32U + languageBytes + faceBytes + indexBytes;
  file_ = candidate.release();
  return true;
}

const Asset::GlyphRecord *Asset::record(uint16_t glyphId,
                                         uint8_t sizeId) const {
  if (!hasGlyph(glyphId, sizeId))
    return nullptr;
  const size_t index = (static_cast<size_t>(glyphId) - 1U) * 3U + sizeId;
  return &records_[index];
}

bool Asset::hasGlyph(uint16_t glyphId, uint8_t sizeId) const {
  if (file_ < 0 || glyphId == 0 || glyphId > glyphCount_ || sizeId > 2)
    return false;
  const size_t index = (static_cast<size_t>(glyphId) - 1U) * 3U + sizeId;
  return index < records_.size() && records_[index].glyphId == glyphId &&
         records_[index].sizeId == sizeId;
}

bool Asset::decodeBitmap(uint32_t offset, uint32_t encodedLength,
                         size_t decodedLength,
                         MapFontVector<uint8_t> &output) {
  if (file_ < 0 || encodedLength == 0 ||
      offset > std::numeric_limits<uint32_t>::max() - payloadOffset_ ||
      ::lseek(file_, static_cast<off_t>(payloadOffset_ + offset), SEEK_SET) < 0)
    return false;
  MapFontVector<uint8_t> encoded(encodedLength);
  if (!readExact(file_, encoded.data(), encoded.size()))
    return false;
  output.clear();
  output.reserve(decodedLength);
  size_t cursor = 0;
  while (cursor < encoded.size()) {
    const uint8_t control = encoded[cursor++];
    const size_t count = static_cast<size_t>(control & 0x7fU) + 1U;
    if (count > decodedLength - output.size())
      return false;
    if ((control & 0x80U) != 0) {
      if (cursor >= encoded.size() || encoded[cursor] > 15)
        return false;
      output.insert(output.end(), count, encoded[cursor++]);
    } else {
      if (count > encoded.size() - cursor)
        return false;
      for (size_t index = 0; index < count; ++index) {
        if (encoded[cursor + index] > 15)
          return false;
        output.push_back(encoded[cursor + index]);
      }
      cursor += count;
    }
  }
  return output.size() == decodedLength;
}

void Asset::evictFor(size_t incomingBytes) {
  while (!cache_.empty() &&
         incomingBytes > kBitmapCacheBytes -
                             std::min(cachedBytes_, kBitmapCacheBytes)) {
    auto oldest = std::min_element(
        cache_.begin(), cache_.end(), [](const CacheEntry &lhs,
                                        const CacheEntry &rhs) {
          return lhs.lastUse < rhs.lastUse;
        });
    cachedBytes_ -= oldest->fill.size() + oldest->distance.size();
    cache_.erase(oldest);
    cacheEvictions_++;
  }
}

void Asset::setView(CacheEntry &entry, GlyphBitmap &bitmap) {
  bitmap.bearingX = entry.record.bearingX;
  bitmap.bearingY = entry.record.bearingY;
  bitmap.advance26_6 = entry.record.advance26_6;
  bitmap.width = entry.record.width;
  bitmap.height = entry.record.height;
  bitmap.fill = entry.fill.data();
  bitmap.distance = entry.distance.data();
}

void Asset::markRuntimeFailure(RuntimeError error) {
  runtimeError_ = error;
  if (consecutiveFailures_ < std::numeric_limits<uint8_t>::max())
    consecutiveFailures_++;
  if (consecutiveFailures_ >= 3)
    runtimeUnhealthy_ = true;
}

void Asset::markRuntimeSuccess() {
  if (!runtimeUnhealthy_) {
    runtimeError_ = RuntimeError::None;
    consecutiveFailures_ = 0;
  }
}

bool Asset::loadGlyph(uint16_t glyphId, uint8_t sizeId,
                      GlyphBitmap &bitmap) {
  if (!healthy())
    return false;
  for (CacheEntry &entry : cache_) {
    if (entry.glyphId == glyphId && entry.sizeId == sizeId) {
      entry.lastUse = ++useCounter_;
      cacheHits_++;
      setView(entry, bitmap);
      markRuntimeSuccess();
      return true;
    }
  }
  const GlyphRecord *source = record(glyphId, sizeId);
  if (source == nullptr) {
    markRuntimeFailure(RuntimeError::MissingGlyph);
    return false;
  }
  cacheMisses_++;
  const size_t pixels = static_cast<size_t>(source->width) * source->height;
  if (pixels > kBitmapCacheBytes / 2U) {
    markRuntimeFailure(RuntimeError::BitmapLimit);
    return false;
  }
  evictFor(pixels * 2U);
  CacheEntry entry;
  entry.glyphId = glyphId;
  entry.sizeId = sizeId;
  entry.lastUse = ++useCounter_;
  entry.record = *source;
  if (!decodeBitmap(source->fillOffset, source->fillLength, pixels,
                    entry.fill) ||
      !decodeBitmap(source->distanceOffset, source->distanceLength, pixels,
                    entry.distance)) {
    markRuntimeFailure(RuntimeError::BitmapReadOrDecode);
    return false;
  }
  cachedBytes_ += pixels * 2U;
  cache_.push_back(std::move(entry));
  setView(cache_.back(), bitmap);
  markRuntimeSuccess();
  return true;
}

} // namespace map_font_asset
