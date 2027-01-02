#include "panel_video.hpp"

#if DEVICE_REMOTE_DEBUG
#include "panel_video_codec.hpp"
#include "../board/board.hpp"
#include "../storage/storage.hpp"

#include <Arduino.h>
#include <esp_heap_caps.h>
#include <esp_rom_crc.h>
#include <fcntl.h>
#include <freertos/queue.h>
#include <freertos/ringbuf.h>

#include <array>
#include <atomic>
#include <cerrno>
#include <cstdio>
#include <cstring>

extern Storage storage;

namespace panel_video {
namespace {

constexpr uint16_t kWidth = 466;
constexpr uint16_t kHeight = 466;
constexpr size_t kFrameBytes = size_t(kWidth) * kHeight * sizeof(uint16_t);
constexpr size_t kCompressedPacketCapacity = 192 * 1024;
constexpr uint32_t kMaximumDurationMs = 50000;
constexpr size_t kUsbChunkPayload = 2048;
constexpr uint32_t kUsbFrameDeadlineMs = 12000;
constexpr uint32_t kUsbRetryMs = 22;
constexpr size_t kWriteBufferBytes = 512 * 1024;
constexpr size_t kDmaWriteBytes = 16 * 1024;

struct Frame {
  uint8_t slot;
  uint32_t sequence;
  uint32_t shownAt;
};

struct PacketHeader {
  char magic[4] = {'B', 'C', 'V', '3'};
  uint32_t size;
  uint32_t sequence;
  uint32_t shownAt;
  uint32_t checksum;
  uint32_t baseSequence;
};
static_assert(sizeof(PacketHeader) == 24);
constexpr size_t kPacketCapacity =
    sizeof(PacketHeader) + literalWordCount(size_t(kWidth) * kHeight) * sizeof(uint16_t);
static_assert(kPacketCapacity < kWriteBufferBytes);

struct ChunkHeader {
  char magic[4] = {'B', 'C', 'S', '3'};
  uint32_t sequence;
  uint32_t offset;
  uint32_t total;
  uint32_t size;
  uint32_t checksum;
};
static_assert(sizeof(ChunkHeader) == 24);

std::array<uint16_t *, 3> frames;
uint8_t *packet = nullptr;
QueueHandle_t available = nullptr;
QueueHandle_t pending = nullptr;
RingbufHandle_t writeQueue = nullptr;
StaticRingbuffer_t writeQueueState;
uint8_t *writeBuffer = nullptr;
uint8_t *dmaWriteBuffer = nullptr;
bool created = false;
uint32_t startedAt = 0;
uint32_t offered = 0;
std::atomic<bool> active{false};
std::atomic<bool> shuttingDown{false};
std::atomic<bool> offering{false};
enum class Mode { Full, Arrow, Follow };
Mode captureMode = Mode::Full;
uint32_t windowEpoch = 0;
std::atomic<uint32_t> fullWrites{0}, windowWrites{0}, unchanged{0};
std::atomic<uint32_t> panelBytes{0}, fullTransferUs{0}, windowTransferUs{0};
std::atomic<bool> finished{false};
std::atomic<bool> encodeFinished{false};
std::atomic<bool> sdFailed{false};
uint32_t peakEncodeUs = 0;
uint32_t queuedFrames = 0;
uint32_t queuedBytes = 0;
uint32_t slotDrops = 0;
uint32_t ringDrops = 0;
uint32_t literalFrames = 0;
char savedPath[40]{};

class WireControl {
public:
  void poll() {
    for (unsigned read = 0; read < 48 && Serial.available(); ++read) {
      const auto byte = static_cast<uint8_t>(Serial.read());
      if (used_ == 0) {
        if (byte == 0xa1)
          used_ = 1;
        else if (byte == 0xa2)
          active.store(false);
        continue;
      }
      data_[used_++ - 1] = byte;
      if (used_ == data_.size() + 1) {
        std::memcpy(&sequence, data_.data(), sizeof(sequence));
        std::memcpy(&offset, data_.data() + sizeof(sequence), sizeof(offset));
        used_ = 0;
      }
    }
  }

  uint32_t sequence = 0;
  uint32_t offset = 0;

private:
  std::array<uint8_t, 8> data_{};
  size_t used_ = 0;
};

void releaseBuffers() {
  for (auto &frame : frames) {
    heap_caps_free(frame);
    frame = nullptr;
  }
  heap_caps_free(packet);
  packet = nullptr;
  if (writeQueue)
    vRingbufferDelete(writeQueue);
  writeQueue = nullptr;
  heap_caps_free(writeBuffer);
  writeBuffer = nullptr;
  heap_caps_free(dmaWriteBuffer);
  dmaWriteBuffer = nullptr;
  if (available)
    vQueueDelete(available);
  if (pending)
    vQueueDelete(pending);
  available = pending = nullptr;
  created = false;
}

bool sendPacket(uint32_t sequence, size_t bytes, WireControl &control) {
  // The serial ring can report success for a write even when an individual
  // USB packet never reaches the host. Only advance on a checked host ACK.
  std::array<uint8_t, sizeof(ChunkHeader) + kUsbChunkPayload> wire;
  const uint32_t started = millis();
  for (size_t offset = 0; offset < bytes;) {
    ChunkHeader chunk;
    chunk.sequence = sequence;
    chunk.offset = offset;
    chunk.total = bytes;
    chunk.size = std::min(kUsbChunkPayload, bytes - offset);
    chunk.checksum = esp_rom_crc32_le(0, packet + offset, chunk.size);
    const size_t chunkBytes = sizeof(chunk) + chunk.size;
    std::memcpy(wire.data(), &chunk, sizeof(chunk));
    std::memcpy(wire.data() + sizeof(chunk), packet + offset, chunk.size);
    uint32_t lastAttempt = millis() - kUsbRetryMs;
    for (;;) {
      if (shuttingDown.load())
        return false;
      control.poll();
      if (control.sequence == sequence && control.offset == offset)
        break;
      if (millis() - started >= kUsbFrameDeadlineMs)
        return false;
      if (millis() - lastAttempt >= kUsbRetryMs &&
          Serial.availableForWrite() >= static_cast<int>(chunkBytes)) {
        (void)Serial.write(wire.data(), chunkBytes);
        lastAttempt = millis();
      }
      vTaskDelay(1);
    }
    offset += chunk.size;
  }
  return true;
}

int createRecording(char (&path)[40]) {
  if (!storage.mapStorageAvailable() || !storage.getSdLoaded())
    return -1;
  const uint32_t seed = millis();
  for (uint32_t attempt = 0; attempt < 32; ++attempt) {
    std::snprintf(path, sizeof(path), "%s/BV%06lX.BCV",
                  storage.mapStorageRoot(),
                  static_cast<unsigned long>((seed + attempt) & 0xffffffU));
    const int descriptor = storage.openDescriptor(path, O_WRONLY | O_CREAT | O_EXCL);
    if (descriptor >= 0 || errno != EEXIST)
      return descriptor;
  }
  return -1;
}

void encodeFrames(void *) {
  uint8_t previous = frames.size();
  uint32_t previousSequence = 0;
  WireControl control;
  Frame frame;
  while (!sdFailed.load() &&
         (active.load() || offering.load() || uxQueueMessagesWaiting(pending) != 0)) {
    control.poll();
    if (xQueueReceive(pending, &frame, pdMS_TO_TICKS(10)) != pdTRUE)
      continue;
    uint8_t *payload = packet + sizeof(PacketHeader);
    const uint32_t began = micros();
    size_t words = encode(
        frames[frame.slot], previous == frames.size() ? nullptr : frames[previous],
        size_t(kWidth) * kHeight, reinterpret_cast<uint16_t *>(payload),
        (kCompressedPacketCapacity - sizeof(PacketHeader)) / sizeof(uint16_t));
    const bool literal = words == 0;
    if (literal) {
      words = encodeLiteral(frames[frame.slot], size_t(kWidth) * kHeight,
                            reinterpret_cast<uint16_t *>(payload),
                            (kPacketCapacity - sizeof(PacketHeader)) / sizeof(uint16_t));
    }
    const uint32_t encodeUs = micros() - began;
    if (encodeUs > peakEncodeUs)
      peakEncodeUs = encodeUs;
    PacketHeader header;
    header.size = words * sizeof(uint16_t);
    header.sequence = frame.sequence;
    header.shownAt = frame.shownAt;
    header.checksum = esp_rom_crc32_le(0, payload, header.size);
    header.baseSequence = literal ? 0 : previousSequence;
    std::memcpy(packet, &header, sizeof(header));
    const size_t bytes = sizeof(header) + header.size;
    if (xRingbufferSend(writeQueue, packet, bytes, 0) != pdTRUE) {
      ++ringDrops;
      xQueueSend(available, &frame.slot, 0);
      continue;
    }
    ++queuedFrames;
    queuedBytes += bytes;
    literalFrames += literal;
    if (previous != frames.size())
      xQueueSend(available, &previous, 0);
    previous = frame.slot;
    previousSequence = frame.sequence;
  }
  encodeFinished.store(true);
  vTaskDelete(nullptr);
}

void recordFrames(void *) {
  char path[40]{};
  const int descriptor = shuttingDown.load() ? -1 : createRecording(path);
  active.store(descriptor >= 0);
  // Shutdown can race the async open. Recheck after publishing active so a
  // late open cannot restart capture after the main loop stopped it.
  if (shuttingDown.load())
    active.store(false);
  const bool encoderStarted = active.load() &&
      xTaskCreatePinnedToCore(encodeFrames, "panel_video_encode", 4096,
                             nullptr, 1, nullptr, 0) == pdPASS;
  if (!encoderStarted) {
    active.store(false);
    if (descriptor >= 0)
      storage.closeDescriptor(descriptor);
    Serial.println("BCVIDEO ERROR sd-open-or-encode-worker");
    finished.store(true);
    vTaskDelete(nullptr);
    return;
  }
  Serial.printf("BCVIDEO READY 466 466 RGB565LE uptimeMs=%lu\n",
                static_cast<unsigned long>(millis()));
  uint32_t payloadBytes = 0;
  uint32_t peakWriteUs = 0;
  uint32_t writeBatches = 0;
  size_t staged = 0;
  bool healthy = true;
  const auto writeStaged = [&]() {
    const uint32_t writeStarted = micros();
    const bool written = storage.writeDescriptor(descriptor, dmaWriteBuffer, staged) == staged;
    peakWriteUs = std::max(peakWriteUs, uint32_t(micros() - writeStarted));
    ++writeBatches;
    if (written) {
      payloadBytes += staged;
      staged = 0;
    }
    return written;
  };
  while (healthy) {
    size_t bytes = 0;
    const bool encoderDone = encodeFinished.load();
    auto *queued = static_cast<uint8_t *>(
        xRingbufferReceiveUpTo(writeQueue, &bytes, encoderDone ? 0 : pdMS_TO_TICKS(20),
                              kDmaWriteBytes - staged));
    if (!queued) {
      if (encoderDone)
        break;
      continue;
    }
    std::memcpy(dmaWriteBuffer + staged, queued, bytes);
    staged += bytes;
    vRingbufferReturnItem(writeQueue, queued);
    // Keep the file offset and source aligned for multi-sector SDMMC DMA.
    // Writing directly from PSRAM makes the S3 driver write one sector at a time.
    if (staged == kDmaWriteBytes)
      healthy = writeStaged();
  }
  if (healthy && staged)
    healthy = writeStaged();
  if (!healthy) {
    active.store(false);
    sdFailed.store(true);
    while (!encodeFinished.load() || offering.load())
      vTaskDelay(1);
  }
  if (healthy && payloadBytes == queuedBytes)
    healthy = storage.syncDescriptor(descriptor) == 0;
  else
    healthy = false;
  const bool closed = storage.closeDescriptor(descriptor) == 0;
  if (healthy && closed && queuedFrames != 0) {
    std::memcpy(savedPath, path, sizeof(savedPath));
    Serial.printf("\nBCVIDEO SD_DONE path=%s offered=%lu recorded=%lu bytes=%lu "
                  "peakEncodeUs=%lu peakWriteUs=%lu uptimeMs=%lu\n",
                  path, static_cast<unsigned long>(offered),
                  static_cast<unsigned long>(queuedFrames),
                  static_cast<unsigned long>(payloadBytes),
                  static_cast<unsigned long>(peakEncodeUs),
                  static_cast<unsigned long>(peakWriteUs),
                  static_cast<unsigned long>(millis()));
    Serial.printf("BCLOSS slot=%lu ring=%lu literal=%lu batches=%lu\n",
                  static_cast<unsigned long>(slotDrops),
                  static_cast<unsigned long>(ringDrops),
                  static_cast<unsigned long>(literalFrames),
                  static_cast<unsigned long>(writeBatches));
    Serial.printf("PANELWIN mode=%s full=%lu partial=%lu unchanged=%lu "
                  "panelBytes=%lu fullTransferUs=%lu partialTransferUs=%lu\n",
                  captureMode == Mode::Follow ? "follow" :
                      (captureMode == Mode::Arrow ? "arrow" : "full"),
                  static_cast<unsigned long>(fullWrites.load()),
                  static_cast<unsigned long>(windowWrites.load()),
                  static_cast<unsigned long>(unchanged.load()),
                  static_cast<unsigned long>(panelBytes.load()),
                  static_cast<unsigned long>(fullTransferUs.load()),
                  static_cast<unsigned long>(windowTransferUs.load()));
  } else {
    Serial.println("\nBCVIDEO ERROR sd-record");
  }
  finished.store(true);
  vTaskDelete(nullptr);
}

void exportFrames(void *) {
  const int descriptor = shuttingDown.load()
      ? -1 : storage.openDescriptor(savedPath, O_RDONLY);
  bool healthy = descriptor >= 0;
  uint32_t sent = 0;
  WireControl control;
  while (healthy && !shuttingDown.load()) {
    PacketHeader header;
    const auto result = storage.readDescriptor(
        descriptor, reinterpret_cast<uint8_t *>(&header), sizeof(header));
    if (!result.error && result.eof && result.returned == 0)
      break;
    healthy = result.returned == sizeof(header) && !result.error &&
              std::memcmp(header.magic, "BCV3", 4) == 0 &&
              header.size > 0 && header.size <= kPacketCapacity - sizeof(header);
    if (!healthy)
      break;
    std::memcpy(packet, &header, sizeof(header));
    const auto payload = storage.readDescriptor(
        descriptor, packet + sizeof(header), header.size);
    healthy = payload.returned == header.size && !payload.error &&
              sendPacket(header.sequence, sizeof(header) + header.size, control);
    if (healthy)
      ++sent;
  }
  if (descriptor >= 0)
    healthy = storage.closeDescriptor(descriptor) == 0 && healthy;
  if (healthy)
    Serial.printf("\nBCVIDEO DONE sent=%lu\n", static_cast<unsigned long>(sent));
  else
    Serial.println("\nBCVIDEO ERROR sd-export");
  finished.store(true);
  vTaskDelete(nullptr);
}

bool isRecordingName(const char *name) {
  return std::strlen(name) == 12 && std::strncmp(name, "BV", 2) == 0 &&
         std::strspn(name + 2, "0123456789ABCDEF") == 6 &&
         std::strcmp(name + 8, ".BCV") == 0;
}

void startExport(const char *name = nullptr) {
  if (!storage.mapStorageAvailable() || !storage.getSdLoaded()) {
    Serial.println("BCVIDEO ERROR no-saved-recording");
    return;
  }
  if (name) {
    if (!isRecordingName(name)) {
      Serial.println("BCVIDEO ERROR invalid-recording-name");
      return;
    }
    std::snprintf(savedPath, sizeof(savedPath), "%s/%s", storage.mapStorageRoot(), name);
  }
  if (savedPath[0] == '\0') {
    Serial.println("BCVIDEO ERROR no-saved-recording");
    return;
  }
  packet = static_cast<uint8_t *>(heap_caps_malloc(kPacketCapacity, MALLOC_CAP_SPIRAM));
  finished.store(false);
  if (!packet || xTaskCreatePinnedToCore(exportFrames, "panel_video_export", 6144,
                                        nullptr, 1, nullptr, 0) != pdPASS) {
    releaseBuffers();
    Serial.println("BCVIDEO ERROR export-worker");
    return;
  }
  created = true;
}

void start(uint32_t now, Mode mode) {
  if (created)
    return;
  for (auto &frame : frames)
    frame = static_cast<uint16_t *>(heap_caps_malloc(kFrameBytes, MALLOC_CAP_SPIRAM));
  packet = static_cast<uint8_t *>(heap_caps_malloc(kPacketCapacity, MALLOC_CAP_SPIRAM));
  writeBuffer = static_cast<uint8_t *>(heap_caps_malloc(
      kWriteBufferBytes, MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT));
  dmaWriteBuffer = static_cast<uint8_t *>(heap_caps_aligned_alloc(
      32, kDmaWriteBytes, MALLOC_CAP_INTERNAL | MALLOC_CAP_DMA));
  if (writeBuffer)
    writeQueue = xRingbufferCreateStatic(
        kWriteBufferBytes, RINGBUF_TYPE_BYTEBUF, writeBuffer, &writeQueueState);
  available = xQueueCreate(frames.size(), sizeof(uint8_t));
  pending = xQueueCreate(frames.size(), sizeof(Frame));
  if (!frames[0] || !frames[1] || !frames[2] || !packet ||
      !writeQueue || !dmaWriteBuffer || !available || !pending) {
    releaseBuffers();
    Serial.println("BCVIDEO ERROR allocation");
    return;
  }
  for (uint8_t slot = 0; slot < frames.size(); ++slot)
    xQueueSend(available, &slot, 0);
  startedAt = now;
  offered = 0;
  captureMode = mode;
  ++windowEpoch;
  fullWrites.store(0);
  windowWrites.store(0);
  unchanged.store(0);
  panelBytes.store(0);
  fullTransferUs.store(0);
  windowTransferUs.store(0);
  peakEncodeUs = 0;
  queuedFrames = queuedBytes = slotDrops = ringDrops = literalFrames = 0;
  sdFailed.store(false);
  encodeFinished.store(false);
  finished.store(false);
  if (xTaskCreatePinnedToCore(recordFrames, "panel_video", 6144, nullptr, 1,
                             nullptr, 0) != pdPASS) {
    active.store(false);
    releaseBuffers();
    Serial.println("BCVIDEO ERROR worker");
    return;
  }
  created = true;
}
} // namespace

void beginShutdown() {
  shuttingDown.store(true);
  active.store(false);
}

bool pollShutdownQuiescence() {
  if (!created)
    return true;
  if (!finished.load())
    return false;
  releaseBuffers();
  return true;
}

void poll(uint32_t now) {
  if constexpr (!board::display::navigationMapMotion)
    return;
  if (shuttingDown.load())
    return;
  if (created && finished.load())
    releaseBuffers();
  if (active.load() && now - startedAt >= kMaximumDurationMs)
    active.store(false);
  if (created)
    return;

  static char command[32];
  static size_t used = 0;
  for (unsigned read = 0; read < sizeof(command) && Serial.available(); ++read) {
    const int ch = Serial.read();
    if (ch == '\r')
      continue;
    if (ch == '\n') {
      if (used < sizeof(command)) {
        command[used] = '\0';
        if (std::strcmp(command, "BCVIDEO START") == 0)
          start(now, Mode::Full);
        else if (std::strcmp(command, "BCVIDEO START PARTIAL") == 0)
          start(now, Mode::Arrow);
        else if (std::strcmp(command, "BCVIDEO START FOLLOW") == 0)
          start(now, Mode::Follow);
        else if (std::strcmp(command, "BCVIDEO EXPORT") == 0)
          startExport();
        else if (std::strncmp(command, "BCVIDEO EXPORT ", 15) == 0)
          startExport(command + 15);
      }
      used = 0;
    } else if (used < sizeof(command)) {
      command[used++] = static_cast<char>(ch);
    }
  }
}

void offer(const uint16_t *pixels, uint16_t width, uint16_t height,
           uint32_t shownAt, uint32_t writtenPixels, uint32_t transferUs) {
  if constexpr (!board::display::navigationMapMotion)
    return;
  if (shuttingDown.load() || !active.load() || width != kWidth || height != kHeight)
    return;
  offering.store(true);
  if (!active.load()) {
    offering.store(false);
    return;
  }
  panelBytes.fetch_add(writtenPixels * sizeof(uint16_t));
  if (writtenPixels == 0) {
    unchanged.fetch_add(1);
  } else if (writtenPixels == uint32_t(width) * height) {
    fullWrites.fetch_add(1);
    fullTransferUs.fetch_add(transferUs);
  } else {
    windowWrites.fetch_add(1);
    windowTransferUs.fetch_add(transferUs);
  }
  const uint32_t sequence = ++offered;
  uint8_t slot;
  if (xQueueReceive(available, &slot, 0) == pdTRUE) {
    std::memcpy(frames[slot], pixels, kFrameBytes);
    const Frame frame{slot, sequence, shownAt};
    if (xQueueSend(pending, &frame, 0) != pdTRUE) {
      xQueueSend(available, &slot, 0);
      ++slotDrops;
    }
  } else {
    ++slotDrops;
  }
  offering.store(false);
}

bool capturing() { return active.load(); }
bool useArrowWindows() { return active.load() && captureMode == Mode::Arrow; }
bool useFollowCamera() { return active.load() && captureMode == Mode::Follow; }
uint32_t arrowWindowEpoch() { return windowEpoch; }
void invalidateArrowWindow() { ++windowEpoch; }

} // namespace panel_video
#endif
