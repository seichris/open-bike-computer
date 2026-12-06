#include "panel_video.hpp"

#if DEVICE_REMOTE_DEBUG && defined(WAVESHARE_AMOLED_175)
#include "panel_video_codec.hpp"

#include <Arduino.h>
#include <esp_heap_caps.h>
#include <esp_rom_crc.h>
#include <freertos/queue.h>

#include <array>
#include <atomic>
#include <cstring>

namespace panel_video {
namespace {

constexpr uint16_t kWidth = 466;
constexpr uint16_t kHeight = 466;
constexpr size_t kFrameBytes = size_t(kWidth) * kHeight * sizeof(uint16_t);
constexpr size_t kPacketCapacity = 192 * 1024;
constexpr uint32_t kMaximumDurationMs = 50000;
constexpr size_t kUsbChunkPayload = 2048;
constexpr uint32_t kUsbFrameDeadlineMs = 1800;
constexpr uint32_t kUsbRetryMs = 22;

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

struct ChunkHeader {
  char magic[4] = {'B', 'C', 'S', '3'};
  uint32_t sequence;
  uint32_t offset;
  uint32_t total;
  uint32_t size;
  uint32_t checksum;
};
static_assert(sizeof(ChunkHeader) == 24);

std::array<uint16_t *, 2> frames;
uint8_t *packet = nullptr;
QueueHandle_t available = nullptr;
QueueHandle_t pending = nullptr;
bool created = false;
uint32_t startedAt = 0;
uint32_t offered = 0;
std::atomic<bool> active{false};
std::atomic<bool> finished{false};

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

void writeFrames(void *) {
  uint32_t sent = 0;
  uint32_t payloadBytes = 0;
  uint32_t peakEncodeUs = 0;
  uint8_t previous = frames.size();
  uint32_t previousSequence = 0;
  WireControl control;
  Frame frame;
  while (active.load() || uxQueueMessagesWaiting(pending) != 0) {
    control.poll();
    if (xQueueReceive(pending, &frame, pdMS_TO_TICKS(10)) != pdTRUE)
      continue;
    uint8_t *payload = packet + sizeof(PacketHeader);
    const uint32_t began = micros();
    const size_t words = encode(
        frames[frame.slot], previous == frames.size() ? nullptr : frames[previous],
        size_t(kWidth) * kHeight, reinterpret_cast<uint16_t *>(payload),
        (kPacketCapacity - sizeof(PacketHeader)) / sizeof(uint16_t));
    const uint32_t encodeUs = micros() - began;
    if (encodeUs > peakEncodeUs)
      peakEncodeUs = encodeUs;
    if (words == 0) {
      xQueueSend(available, &frame.slot, 0);
      continue;
    }
    PacketHeader header;
    header.size = words * sizeof(uint16_t);
    header.sequence = frame.sequence;
    header.shownAt = frame.shownAt;
    header.checksum = esp_rom_crc32_le(0, payload, header.size);
    header.baseSequence = previousSequence;
    std::memcpy(packet, &header, sizeof(header));
    const size_t bytes = sizeof(header) + header.size;
    if (sendPacket(frame.sequence, bytes, control)) {
      ++sent;
      payloadBytes += header.size;
      if (previous != frames.size())
        xQueueSend(available, &previous, 0);
      previous = frame.slot;
      previousSequence = frame.sequence;
    } else {
      xQueueSend(available, &frame.slot, 0);
    }
  }
  Serial.printf("\nBCVIDEO DONE offered=%lu sent=%lu bytes=%lu peakEncodeUs=%lu\n",
                static_cast<unsigned long>(offered),
                static_cast<unsigned long>(sent),
                static_cast<unsigned long>(payloadBytes),
                static_cast<unsigned long>(peakEncodeUs));
  finished.store(true);
  vTaskDelete(nullptr);
}

void start(uint32_t now) {
  if (created)
    return;
  for (auto &frame : frames)
    frame = static_cast<uint16_t *>(heap_caps_malloc(kFrameBytes, MALLOC_CAP_SPIRAM));
  packet = static_cast<uint8_t *>(heap_caps_malloc(kPacketCapacity, MALLOC_CAP_SPIRAM));
  available = xQueueCreate(frames.size(), sizeof(uint8_t));
  pending = xQueueCreate(frames.size(), sizeof(Frame));
  if (!frames[0] || !frames[1] || !packet || !available || !pending) {
    releaseBuffers();
    Serial.println("BCVIDEO ERROR allocation");
    return;
  }
  for (uint8_t slot = 0; slot < frames.size(); ++slot)
    xQueueSend(available, &slot, 0);
  startedAt = now;
  offered = 0;
  finished.store(false);
  active.store(true);
  if (xTaskCreatePinnedToCore(writeFrames, "panel_video", 6144, nullptr, 1,
                             nullptr, 0) != pdPASS) {
    active.store(false);
    releaseBuffers();
    Serial.println("BCVIDEO ERROR worker");
    return;
  }
  created = true;
  Serial.println("BCVIDEO READY 466 466 RGB565LE");
}
} // namespace

void poll(uint32_t now) {
  if (created && finished.load())
    releaseBuffers();
  if (active.load() && now - startedAt >= kMaximumDurationMs)
    active.store(false);
  if (created)
    return;

  static char command[24];
  static size_t used = 0;
  for (unsigned read = 0; read < sizeof(command) && Serial.available(); ++read) {
    const int ch = Serial.read();
    if (ch == '\r')
      continue;
    if (ch == '\n') {
      if (used < sizeof(command)) {
        command[used] = '\0';
        if (std::strcmp(command, "BCVIDEO START") == 0)
          start(now);
      }
      used = 0;
    } else if (used < sizeof(command)) {
      command[used++] = static_cast<char>(ch);
    }
  }
}

void offer(const uint16_t *pixels, uint16_t width, uint16_t height,
           uint32_t shownAt) {
  if (!active.load() || width != kWidth || height != kHeight)
    return;
  const uint32_t sequence = ++offered;
  uint8_t slot;
  if (xQueueReceive(available, &slot, 0) != pdTRUE)
    return;
  std::memcpy(frames[slot], pixels, kFrameBytes);
  const Frame frame{slot, sequence, shownAt};
  xQueueSend(pending, &frame, 0);
}

} // namespace panel_video
#elif DEVICE_REMOTE_DEBUG
namespace panel_video {
void poll(uint32_t) {}
void offer(const uint16_t *, uint16_t, uint16_t, uint32_t) {}
} // namespace panel_video
#endif
