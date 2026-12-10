#pragma once

#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <cstring>

// Apple Media Service (AMS) wire format: no BLE stack, clock or allocation, so
// the parsing and playback-position rules are host-testable. The iPhone hosts
// the service; the bike computer is its GATT client on the existing link.
// https://developer.apple.com/library/archive/documentation/CoreBluetooth/Reference/AppleMediaService_Reference/
namespace apple_media {

// 128-bit UUIDs in the little-endian byte order NimBLE stores.
// 89D3502B-0F36-433A-8EF4-C502AD55F8DC
constexpr uint8_t SERVICE_UUID[16] = {0xDC, 0xF8, 0x55, 0xAD, 0x02, 0xC5, 0xF4, 0x8E,
                                      0x3A, 0x43, 0x36, 0x0F, 0x2B, 0x50, 0xD3, 0x89};
// 9B3C81D8-57B1-4A8A-B8DF-0E56F7CA51C2
constexpr uint8_t REMOTE_COMMAND_UUID[16] = {0xC2, 0x51, 0xCA, 0xF7, 0x56, 0x0E, 0xDF, 0xB8,
                                             0x8A, 0x4A, 0xB1, 0x57, 0xD8, 0x81, 0x3C, 0x9B};
// 2F7CABCE-808D-411F-9A0C-BB92BA96C102
constexpr uint8_t ENTITY_UPDATE_UUID[16] = {0x02, 0xC1, 0x96, 0xBA, 0x92, 0xBB, 0x0C, 0x9A,
                                            0x1F, 0x41, 0x8D, 0x80, 0xCE, 0xAB, 0x7C, 0x2F};

enum class Command : uint8_t {
  Play = 0,
  Pause = 1,
  TogglePlayPause = 2,
  NextTrack = 3,
  PreviousTrack = 4,
  VolumeUp = 5,
  VolumeDown = 6,
};
constexpr uint8_t COMMAND_ID_LIMIT = 14; // AMS defines IDs 0...13

enum class Entity : uint8_t { Player = 0, Queue = 1, Track = 2 };
namespace player_attribute {
constexpr uint8_t NAME = 0, PLAYBACK_INFO = 1, VOLUME = 2;
}
namespace track_attribute {
constexpr uint8_t ARTIST = 0, ALBUM = 1, TITLE = 2, DURATION = 3;
}
constexpr uint8_t UPDATE_FLAG_TRUNCATED = 1;

enum class PlaybackState : uint8_t {
  Paused = 0,
  Playing = 1,
  Rewinding = 2,
  FastForwarding = 3,
};

// What the bike computer subscribes to, written to Entity Update one entity at
// a time: entity ID followed by the attribute IDs.
constexpr uint8_t PLAYER_SUBSCRIPTION[] = {
    static_cast<uint8_t>(Entity::Player), player_attribute::NAME,
    player_attribute::PLAYBACK_INFO};
constexpr uint8_t TRACK_SUBSCRIPTION[] = {
    static_cast<uint8_t>(Entity::Track), track_attribute::ARTIST,
    track_attribute::ALBUM, track_attribute::TITLE, track_attribute::DURATION};

struct NowPlaying {
  char player[32] = "";
  char title[96] = "";
  char artist[64] = "";
  char album[64] = "";
  bool hasPlaybackInfo = false;
  PlaybackState state = PlaybackState::Paused;
  float rate = 0.0f;
  float elapsedSeconds = 0.0f; // position when elapsedAtMs was sampled
  uint32_t elapsedAtMs = 0;
  bool hasDuration = false;
  float durationSeconds = 0.0f;
  uint16_t commands = 0; // bit per Command the current player accepts
  uint32_t revision = 0; // bumps on every accepted change
};

constexpr uint16_t commandBit(Command command) {
  return static_cast<uint16_t>(1U << static_cast<uint8_t>(command));
}
inline bool supports(const NowPlaying &now, Command command) {
  return (now.commands & commandBit(command)) != 0;
}

// Copies UTF-8 into a fixed buffer, cutting on a code-point boundary and
// dropping control bytes. Returns true when the stored text changed.
inline bool storeText(char *destination, std::size_t capacity,
                      const uint8_t *source, std::size_t length) {
  char next[128];
  if (capacity > sizeof(next))
    capacity = sizeof(next);
  std::size_t written = 0;
  std::size_t index = 0;
  while (index < length) {
    const uint8_t lead = source[index];
    std::size_t size = 1;
    if (lead >= 0xF8) { // never valid in UTF-8
      ++index;
      continue;
    }
    if (lead >= 0xF0)
      size = 4;
    else if (lead >= 0xE0)
      size = 3;
    else if (lead >= 0xC0)
      size = 2;
    else if (lead >= 0x80) { // stray continuation byte
      ++index;
      continue;
    }
    if (index + size > length || written + size >= capacity)
      break;
    bool valid = true;
    for (std::size_t offset = 1; offset < size; ++offset)
      if ((source[index + offset] & 0xC0) != 0x80)
        valid = false;
    if (!valid) {
      ++index;
      continue;
    }
    if (size == 1 && lead < 0x20) { // tabs and newlines become one space
      if (written > 0 && next[written - 1] != ' ')
        next[written++] = ' ';
    } else {
      std::memcpy(next + written, source + index, size);
      written += size;
    }
    index += size;
  }
  while (written > 0 && next[written - 1] == ' ')
    --written;
  next[written] = '\0';
  if (std::strcmp(destination, next) == 0)
    return false;
  std::memcpy(destination, next, written + 1);
  return true;
}

// "PlaybackState,PlaybackRate,ElapsedTime", for example "1,1.0,42.5". An empty
// value means no player is active.
inline bool parsePlaybackInfo(const uint8_t *value, std::size_t length,
                              PlaybackState &state, float &rate,
                              float &elapsedSeconds) {
  char text[48];
  if (length == 0 || length >= sizeof(text))
    return false;
  std::memcpy(text, value, length);
  text[length] = '\0';
  char *end = nullptr;
  const long rawState = std::strtol(text, &end, 10);
  if (end == text || *end != ',' || rawState < 0 || rawState > 3)
    return false;
  const char *rateText = end + 1;
  const float parsedRate = std::strtof(rateText, &end);
  if (end == rateText || *end != ',')
    return false;
  const char *elapsedText = end + 1;
  const float parsedElapsed = std::strtof(elapsedText, &end);
  if (end == elapsedText || *end != '\0')
    return false;
  if (!(parsedRate >= -32.0f && parsedRate <= 32.0f) ||
      !(parsedElapsed >= 0.0f && parsedElapsed <= 360000.0f))
    return false;
  state = static_cast<PlaybackState>(rawState);
  rate = parsedRate;
  elapsedSeconds = parsedElapsed;
  return true;
}

inline bool parseSeconds(const uint8_t *value, std::size_t length,
                         float &seconds) {
  char text[24];
  if (length == 0 || length >= sizeof(text))
    return false;
  std::memcpy(text, value, length);
  text[length] = '\0';
  char *end = nullptr;
  const float parsed = std::strtof(text, &end);
  if (end == text || *end != '\0' || !(parsed > 0.0f && parsed <= 360000.0f))
    return false;
  seconds = parsed;
  return true;
}

// One Entity Update notification: EntityID, AttributeID, flags, UTF-8 value.
// Returns true when the notification changed what is shown.
inline bool applyEntityUpdate(NowPlaying &now, const uint8_t *data,
                              std::size_t length, uint32_t nowMs) {
  if (data == nullptr || length < 3)
    return false;
  const uint8_t entity = data[0];
  const uint8_t attribute = data[1];
  const uint8_t *value = data + 3;
  const std::size_t valueLength = length - 3;
  bool changed = false;
  if (entity == static_cast<uint8_t>(Entity::Player)) {
    if (attribute == player_attribute::NAME) {
      changed = storeText(now.player, sizeof(now.player), value, valueLength);
    } else if (attribute == player_attribute::PLAYBACK_INFO) {
      PlaybackState state = PlaybackState::Paused;
      float rate = 0.0f, elapsed = 0.0f;
      if (parsePlaybackInfo(value, valueLength, state, rate, elapsed)) {
        now.hasPlaybackInfo = true;
        now.state = state;
        now.rate = rate;
        now.elapsedSeconds = elapsed;
        now.elapsedAtMs = nowMs;
        changed = true;
      } else if (now.hasPlaybackInfo) {
        now.hasPlaybackInfo = false;
        now.state = PlaybackState::Paused;
        now.rate = 0.0f;
        now.elapsedSeconds = 0.0f;
        changed = true;
      }
    }
  } else if (entity == static_cast<uint8_t>(Entity::Track)) {
    switch (attribute) {
    case track_attribute::ARTIST:
      changed = storeText(now.artist, sizeof(now.artist), value, valueLength);
      break;
    case track_attribute::ALBUM:
      changed = storeText(now.album, sizeof(now.album), value, valueLength);
      break;
    case track_attribute::TITLE:
      changed = storeText(now.title, sizeof(now.title), value, valueLength);
      break;
    case track_attribute::DURATION: {
      float seconds = 0.0f;
      const bool has = parseSeconds(value, valueLength, seconds);
      changed = has != now.hasDuration ||
                (has && seconds != now.durationSeconds);
      now.hasDuration = has;
      now.durationSeconds = has ? seconds : 0.0f;
      break;
    }
    default:
      break;
    }
  }
  if (changed)
    ++now.revision;
  return changed;
}

// A Remote Command notification lists the command IDs the player accepts now.
inline bool applySupportedCommands(NowPlaying &now, const uint8_t *data,
                                   std::size_t length) {
  uint16_t commands = 0;
  for (std::size_t index = 0; data != nullptr && index < length; ++index)
    if (data[index] < COMMAND_ID_LIMIT)
      commands = static_cast<uint16_t>(commands | (1U << data[index]));
  if (commands == now.commands)
    return false;
  now.commands = commands;
  ++now.revision;
  return true;
}

// The phone reports the position only when playback changes; in between the
// device advances it at the reported rate and stops at the track's end.
inline float elapsedAt(const NowPlaying &now, uint32_t nowMs) {
  if (!now.hasPlaybackInfo)
    return 0.0f;
  float elapsed = now.elapsedSeconds;
  if (now.state != PlaybackState::Paused) {
    const uint32_t sinceMs = nowMs - now.elapsedAtMs; // wraps with millis()
    elapsed += now.rate * (static_cast<float>(sinceMs) / 1000.0f);
  }
  if (elapsed < 0.0f)
    elapsed = 0.0f;
  if (now.hasDuration && elapsed > now.durationSeconds)
    elapsed = now.durationSeconds;
  return elapsed;
}

} // namespace apple_media
