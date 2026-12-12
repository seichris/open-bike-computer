#pragma once

#include "../../apple_media/apple_media_protocol.hpp"
#include "../../i18n/i18n.hpp"

#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstring>

// Pure presentation model for the Music screen: no LVGL or BLE access, so the
// wording, transport and progress rules are host-testable.
namespace music_screen {

// Where the link to the iPhone's media service stands.
enum class Link : uint8_t {
  NoPhone,      // no authenticated iPhone connection
  NeedsPairing, // connected, but iOS has not been asked or the rider declined
  Pairing,      // the iPhone is showing its pairing request
  Connecting,   // paired; finding and subscribing to the media service
  Ready,
  Unavailable,  // paired, but the iPhone did not offer the media service
  NoTouch,      // this board has no touch panel to pair or control with
};

struct Input {
  Link link = Link::NoPhone;
  apple_media::NowPlaying now{};
  uint32_t nowMs = 0;
};

struct Model {
  Link link = Link::NoPhone;
  char title[sizeof(apple_media::NowPlaying::title)] = "";
  char subtitle[sizeof(apple_media::NowPlaying::artist)] = "";
  char source[sizeof(apple_media::NowPlaying::player)] = "";
  bool showPairAction = false; // one button that asks iOS to pair
  bool showTransport = false;  // previous, play or pause, next
  bool playing = false;
  bool canToggle = false, canPrevious = false, canNext = false;
  bool hasProgress = false;
  uint16_t progressPermille = 0;
  uint32_t elapsedSeconds = 0, durationSeconds = 0;

  bool operator==(const Model &other) const {
    return link == other.link && std::strcmp(title, other.title) == 0 &&
           std::strcmp(subtitle, other.subtitle) == 0 &&
           std::strcmp(source, other.source) == 0 &&
           showPairAction == other.showPairAction &&
           showTransport == other.showTransport && playing == other.playing &&
           canToggle == other.canToggle && canPrevious == other.canPrevious &&
           canNext == other.canNext && hasProgress == other.hasProgress &&
           progressPermille == other.progressPermille &&
           elapsedSeconds == other.elapsedSeconds &&
           durationSeconds == other.durationSeconds;
  }
  bool operator!=(const Model &other) const { return !(*this == other); }
};

template <std::size_t N> inline void copyText(char (&out)[N], const char *text) {
  std::snprintf(out, N, "%s", text == nullptr ? "" : text);
}

// What one Unicode code point becomes on the glass. The UI fonts carry ASCII
// only, so accented Latin letters fold to their base letter and typographic
// punctuation to its plain form. Anything else (Chinese, Arabic, Cyrillic,
// emoji) has no glyph and is dropped.
inline const char *displayForm(uint32_t codePoint, char single[2]) {
  static constexpr char latin1[] = // U+00C0...U+00FF, '*' = no base letter
      "AAAAAA*CEEEEIIIIDNOOOOO*OUUUUY**"
      "aaaaaa*ceeeeiiiidnooooo*ouuuuy*y";
  static constexpr char extendedA[] = // U+0100...U+017F
      "AaAaAaCcCcCcCcDdDdEeEeEeEeEeGgGgGgGgHhHhIiIiIiIiIiIiJjKkkLlLlLlLlLl"
      "NnNnNnnNnOoOoOo**RrRrRrSsSsSsSsTtTtTtUuUuUuUuUuUuWwYyYZzZzZzs";
  static_assert(sizeof(latin1) == 65 && sizeof(extendedA) == 129);
  single[1] = '\0';
  if (codePoint >= 0x20 && codePoint < 0x7F) {
    single[0] = static_cast<char>(codePoint);
    return single;
  }
  switch (codePoint) {
  case 0x00A0: return " ";
  case 0x00C6: return "AE";
  case 0x00E6: return "ae";
  case 0x00DE: return "Th";
  case 0x00FE: return "th";
  case 0x00DF: return "ss";
  case 0x0152: return "OE";
  case 0x0153: return "oe";
  case 0x2018: case 0x2019: case 0x201A: case 0x2032: return "'";
  case 0x201C: case 0x201D: case 0x201E: case 0x2033: return "\"";
  case 0x2010: case 0x2011: case 0x2012: case 0x2013: case 0x2014:
  case 0x2015: case 0x2022: return "-";
  case 0x2026: return "...";
  default: break;
  }
  char folded = '*';
  if (codePoint >= 0x00C0 && codePoint <= 0x00FF)
    folded = latin1[codePoint - 0x00C0];
  else if (codePoint >= 0x0100 && codePoint <= 0x017F)
    folded = extendedA[codePoint - 0x0100];
  if (folded == '*')
    return "";
  single[0] = folded;
  return single;
}

// Copies UTF-8 as text the fonts can draw; returns false when the source had
// characters but none of them can be shown.
template <std::size_t N>
inline bool copyDisplayText(char (&out)[N], const char *utf8) {
  std::size_t written = 0;
  const auto *bytes = reinterpret_cast<const unsigned char *>(utf8);
  bool hadText = false;
  while (*bytes != 0) {
    uint32_t codePoint = *bytes;
    std::size_t size = 1;
    if (codePoint >= 0xF0) {
      size = 4;
      codePoint &= 0x07;
    } else if (codePoint >= 0xE0) {
      size = 3;
      codePoint &= 0x0F;
    } else if (codePoint >= 0xC0) {
      size = 2;
      codePoint &= 0x1F;
    } else if (codePoint >= 0x80) {
      ++bytes;
      continue;
    }
    bool valid = true;
    for (std::size_t offset = 1; offset < size; ++offset) {
      if ((bytes[offset] & 0xC0) != 0x80) {
        valid = false;
        break;
      }
      codePoint = (codePoint << 6) | (bytes[offset] & 0x3F);
    }
    if (!valid) {
      ++bytes;
      continue;
    }
    bytes += size;
    hadText = true;
    char single[2];
    for (const char *form = displayForm(codePoint, single); *form != '\0';
         ++form) {
      const bool space = *form == ' ';
      if (space && (written == 0 || out[written - 1] == ' '))
        continue; // dropped characters must not leave double spaces
      if (written + 1 < N)
        out[written++] = *form;
    }
  }
  while (written > 0 && out[written - 1] == ' ')
    --written;
  out[written] = '\0';
  return written > 0 || !hadText;
}

// The command the centre button sends: the player's own toggle when it has
// one, otherwise the explicit opposite of what it is doing.
inline apple_media::Command toggleCommand(const apple_media::NowPlaying &now) {
  using apple_media::Command;
  if (apple_media::supports(now, Command::TogglePlayPause))
    return Command::TogglePlayPause;
  return now.hasPlaybackInfo &&
                 now.state != apple_media::PlaybackState::Paused
             ? Command::Pause
             : Command::Play;
}

inline Model present(const Input &input) {
  using apple_media::Command;
  using i18n::Text;
  using i18n::tr;
  Model model;
  model.link = input.link;
  switch (input.link) {
  case Link::NoPhone:
    copyText(model.title, tr(Text::MusicNoIphone));
    copyText(model.subtitle, tr(Text::MusicNoIphoneDetail));
    return model;
  case Link::NeedsPairing:
    copyText(model.title, tr(Text::MusicPairWithIphone));
    copyText(model.subtitle, tr(Text::MusicPairDetail));
    model.showPairAction = true;
    return model;
  case Link::Pairing:
    copyText(model.title, tr(Text::MusicConfirmOnIphone));
    copyText(model.subtitle, tr(Text::MusicConfirmDetail));
    return model;
  case Link::Connecting:
    copyText(model.title, tr(Text::MusicConnecting));
    return model;
  case Link::Unavailable:
    copyText(model.title, tr(Text::MusicUnavailable));
    copyText(model.subtitle, tr(Text::MusicReconnectIphone));
    return model;
  case Link::NoTouch:
    copyText(model.title, tr(Text::MusicUnavailable));
    copyText(model.subtitle, tr(Text::MusicNeedsTouchScreen));
    return model;
  case Link::Ready:
    break;
  }

  const apple_media::NowPlaying &now = input.now;
  model.showTransport = true;
  model.playing =
      now.hasPlaybackInfo && now.state != apple_media::PlaybackState::Paused;
  model.canToggle = apple_media::supports(now, toggleCommand(now));
  model.canPrevious = apple_media::supports(now, Command::PreviousTrack);
  model.canNext = apple_media::supports(now, Command::NextTrack);
  copyDisplayText(model.source, now.player);
  if (now.title[0] == '\0') {
    copyText(model.title, tr(Text::MusicNothingPlaying));
  } else {
    // A title in a script the fonts lack still gets a line of its own.
    if (!copyDisplayText(model.title, now.title))
      copyText(model.title, tr(Text::MusicNowPlaying));
    copyDisplayText(model.subtitle, now.artist);
    if (model.subtitle[0] == '\0')
      copyDisplayText(model.subtitle, now.album);
  }
  if (now.hasPlaybackInfo && now.hasDuration && now.durationSeconds >= 1.0f) {
    const float elapsed = apple_media::elapsedAt(now, input.nowMs);
    model.hasProgress = true;
    model.elapsedSeconds = static_cast<uint32_t>(elapsed);
    model.durationSeconds = static_cast<uint32_t>(now.durationSeconds + 0.5f);
    if (model.elapsedSeconds > model.durationSeconds)
      model.elapsedSeconds = model.durationSeconds;
    // Whole seconds drive the bar too, so the model changes once a second.
    const float permille = static_cast<float>(model.elapsedSeconds) * 1000.0f /
                           now.durationSeconds;
    model.progressPermille =
        permille >= 1000.0f ? 1000 : static_cast<uint16_t>(permille + 0.5f);
  }
  return model;
}

// "3:07", or "1:02:45" from one hour. Formatted into a buffer that holds any
// value, then cut to the caller's size, so no compiler sees a short write.
template <std::size_t N>
inline void formatClock(char (&out)[N], uint32_t seconds) {
  const unsigned hours = seconds / 3600, minutes = (seconds / 60) % 60;
  char text[40];
  if (hours > 0)
    std::snprintf(text, sizeof(text), "%u:%02u:%02u", hours, minutes,
                  static_cast<unsigned>(seconds % 60));
  else
    std::snprintf(text, sizeof(text), "%u:%02u", minutes,
                  static_cast<unsigned>(seconds % 60));
  std::size_t length = 0;
  for (; length + 1 < N && text[length] != '\0'; ++length)
    out[length] = text[length];
  out[length] = '\0';
}

} // namespace music_screen
