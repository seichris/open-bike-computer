#pragma once

#include <cstddef>
#include <cstdint>
#include <cstdlib>

#if defined(ARDUINO) && defined(BOARD_HAS_PSRAM)
#include <esp_heap_caps.h>
#endif

namespace map_transfer {

// The ESP32-S3 SDMMC driver can only DMA from internal memory. It sends a
// PSRAM or unaligned source one 512-byte command at a time, each with its own
// card status wait. Collecting map payload in one internal, sector-aligned
// block lets FatFs hand it over as a single multi-block command instead.
constexpr size_t kMapStreamWriteBufferBytes = 8192;
constexpr size_t kMapStreamWriteBufferMinimumBytes = 2048;
// What must stay available to TLS, BLE and Wi-Fi after the allocation. A
// smaller buffer, or none, only makes the upload slower.
constexpr size_t kMapStreamWriteBufferFreeReserve = 32768;
constexpr size_t kMapStreamWriteBufferLargestReserve = 16384;

constexpr size_t mapStreamWriteBufferBytes(size_t freeBytes,
                                           size_t largestBlock,
                                           size_t maximumBytes) {
  for (size_t bytes = kMapStreamWriteBufferBytes;
       bytes >= kMapStreamWriteBufferMinimumBytes; bytes /= 2) {
    if (bytes <= maximumBytes &&
        freeBytes >= bytes + kMapStreamWriteBufferFreeReserve &&
        largestBlock >= bytes + kMapStreamWriteBufferLargestReserve)
      return bytes;
  }
  return 0;
}

// Internal DMA memory of kMapStreamWriteBufferBytes that another part of the
// firmware keeps and can spare during an upload. The upload then takes nothing
// from the heap. borrow() returns null when it has nothing to spare.
struct MapStreamWriteMemoryLoan {
  uint8_t *(*borrow)() = nullptr;
  void (*giveBack)() = nullptr;
};

// Held for the payload phase of one upload. Capacity 0 is valid and means
// that the caller writes directly.
class MapStreamWriteBuffer final {
public:
  MapStreamWriteBuffer() = default;
  ~MapStreamWriteBuffer() { release(); }
  MapStreamWriteBuffer(const MapStreamWriteBuffer &) = delete;
  MapStreamWriteBuffer &operator=(const MapStreamWriteBuffer &) = delete;

  void reserve(size_t maximumBytes, const MapStreamWriteMemoryLoan &loan = {}) {
    release();
    if (loan.borrow != nullptr && maximumBytes >= kMapStreamWriteBufferBytes) {
      data_ = loan.borrow();
      if (data_ != nullptr) {
        giveBack_ = loan.giveBack;
        capacity_ = kMapStreamWriteBufferBytes;
        return;
      }
    }
#if defined(ARDUINO) && defined(BOARD_HAS_PSRAM)
    constexpr uint32_t caps =
        MALLOC_CAP_INTERNAL | MALLOC_CAP_DMA | MALLOC_CAP_8BIT;
    const size_t bytes = mapStreamWriteBufferBytes(
        heap_caps_get_free_size(caps), heap_caps_get_largest_free_block(caps),
        maximumBytes);
    if (bytes != 0)
      data_ = static_cast<uint8_t *>(heap_caps_aligned_alloc(4, bytes, caps));
#else
    const size_t bytes =
        mapStreamWriteBufferBytes(SIZE_MAX, SIZE_MAX, maximumBytes);
    if (bytes != 0)
      data_ = static_cast<uint8_t *>(std::malloc(bytes));
#endif
    capacity_ = data_ != nullptr ? bytes : 0;
  }

  void release() {
    if (giveBack_ != nullptr) {
      giveBack_();
      giveBack_ = nullptr;
      data_ = nullptr;
    }
#if defined(ARDUINO) && defined(BOARD_HAS_PSRAM)
    heap_caps_free(data_);
#else
    std::free(data_);
#endif
    data_ = nullptr;
    capacity_ = 0;
    used = 0;
  }

  uint8_t *data() const { return data_; }
  size_t capacity() const { return capacity_; }

  size_t used = 0;

private:
  uint8_t *data_ = nullptr;
  size_t capacity_ = 0;
  void (*giveBack_)() = nullptr;
};

} // namespace map_transfer
