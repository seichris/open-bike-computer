#include "../../lib/gui/src/musicPresenter.hpp"

#include <cassert>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

using apple_media::Command;
using apple_media::NowPlaying;
using music_screen::Link;

namespace {

std::vector<uint8_t> update(uint8_t entity, uint8_t attribute,
                            const std::string &value, uint8_t flags = 0) {
  std::vector<uint8_t> bytes{entity, attribute, flags};
  bytes.insert(bytes.end(), value.begin(), value.end());
  return bytes;
}

bool apply(NowPlaying &now, uint8_t entity, uint8_t attribute,
           const std::string &value, uint32_t nowMs = 0) {
  const auto bytes = update(entity, attribute, value);
  return apple_media::applyEntityUpdate(now, bytes.data(), bytes.size(), nowMs);
}

void testUuidsMatchTheAppleSpecification() {
  // Byte-reversed forms of the documented UUID strings.
  assert(apple_media::SERVICE_UUID[15] == 0x89 &&
         apple_media::SERVICE_UUID[0] == 0xDC);
  assert(apple_media::REMOTE_COMMAND_UUID[15] == 0x9B &&
         apple_media::REMOTE_COMMAND_UUID[0] == 0xC2);
  assert(apple_media::ENTITY_UPDATE_UUID[15] == 0x2F &&
         apple_media::ENTITY_UPDATE_UUID[0] == 0x02);
  const auto text = [](const uint8_t *uuid) {
    char out[37];
    std::snprintf(out, sizeof(out),
                  "%02X%02X%02X%02X-%02X%02X-%02X%02X-%02X%02X-"
                  "%02X%02X%02X%02X%02X%02X",
                  uuid[15], uuid[14], uuid[13], uuid[12], uuid[11], uuid[10],
                  uuid[9], uuid[8], uuid[7], uuid[6], uuid[5], uuid[4], uuid[3],
                  uuid[2], uuid[1], uuid[0]);
    return std::string(out);
  };
  assert(text(apple_media::SERVICE_UUID) ==
         "89D3502B-0F36-433A-8EF4-C502AD55F8DC");
  assert(text(apple_media::REMOTE_COMMAND_UUID) ==
         "9B3C81D8-57B1-4A8A-B8DF-0E56F7CA51C2");
  assert(text(apple_media::ENTITY_UPDATE_UUID) ==
         "2F7CABCE-808D-411F-9A0C-BB92BA96C102");
  static_assert(sizeof(apple_media::PLAYER_SUBSCRIPTION) == 3);
  static_assert(apple_media::TRACK_SUBSCRIPTION[0] == 2);
  static_assert(sizeof(apple_media::TRACK_SUBSCRIPTION) == 5);
}

void testEntityUpdatesBuildTheTrack() {
  NowPlaying now;
  assert(apply(now, 0, 0, "Spotify"));
  assert(apply(now, 2, 2, "Tour de France"));
  assert(apply(now, 2, 0, "Kraftwerk"));
  assert(apply(now, 2, 1, "Tour de France Soundtracks"));
  assert(apply(now, 2, 3, "306.933"));
  assert(apply(now, 0, 1, "1,1.0,12.5", 1000));
  assert(std::strcmp(now.player, "Spotify") == 0);
  assert(std::strcmp(now.title, "Tour de France") == 0);
  assert(std::strcmp(now.artist, "Kraftwerk") == 0);
  assert(now.hasDuration && std::fabs(now.durationSeconds - 306.933f) < 0.01f);
  assert(now.hasPlaybackInfo &&
         now.state == apple_media::PlaybackState::Playing);
  assert(now.revision == 6);
  // A repeated value is not a change, so the screen is left alone.
  assert(!apply(now, 2, 2, "Tour de France"));
  assert(now.revision == 6);
  // An empty title is how iOS says the track went away.
  assert(apply(now, 2, 2, ""));
  assert(now.title[0] == '\0');
  // Queue updates and unknown attributes are ignored.
  assert(!apply(now, 1, 0, "3"));
  assert(!apply(now, 2, 9, "x"));
  const uint8_t tooShort[] = {2, 2};
  assert(!apple_media::applyEntityUpdate(now, tooShort, sizeof(tooShort), 0));
  assert(!apple_media::applyEntityUpdate(now, nullptr, 0, 0));
}

void testTextIsBoundedAndClean() {
  NowPlaying now;
  // 40 three-byte characters cannot fit the 64-byte artist field: the copy
  // stops on a character boundary and stays valid UTF-8.
  std::string wide;
  for (int index = 0; index < 40; ++index)
    wide += "\xE6\x97\xA5";
  assert(apply(now, 2, 0, wide));
  assert(std::strlen(now.artist) == 63);
  assert(std::strlen(now.artist) % 3 == 0);
  // Control characters fold into single spaces; stray bytes are dropped.
  assert(apply(now, 2, 2, std::string("Line one\r\nLine\ttwo \xFF\x80") + "!"));
  assert(std::strcmp(now.title, "Line one Line two !") == 0);
  // A truncated multi-byte character at the end of a notification is dropped.
  assert(apply(now, 2, 1, "Caf\xC3"));
  assert(std::strcmp(now.album, "Caf") == 0);
}

void testPlaybackInfoAndElapsedTime() {
  NowPlaying now;
  assert(apply(now, 2, 3, "200"));
  assert(apply(now, 0, 1, "1,1.0,10.0", 5000));
  assert(std::fabs(apple_media::elapsedAt(now, 5000) - 10.0f) < 0.01f);
  assert(std::fabs(apple_media::elapsedAt(now, 65000) - 70.0f) < 0.01f);
  // The position stops at the end of the track.
  assert(std::fabs(apple_media::elapsedAt(now, 400000) - 200.0f) < 0.01f);
  // Half speed, as podcasts and audiobooks report.
  assert(apply(now, 0, 1, "1,0.5,10.0", 5000));
  assert(std::fabs(apple_media::elapsedAt(now, 25000) - 20.0f) < 0.01f);
  // Paused holds the reported position however long ago it was reported.
  assert(apply(now, 0, 1, "0,0.0,42.25", 5000));
  assert(std::fabs(apple_media::elapsedAt(now, 900000) - 42.25f) < 0.01f);
  // millis() wrap between the report and now.
  assert(apply(now, 0, 1, "1,1.0,5.0", 0xFFFFFC18u));
  assert(std::fabs(apple_media::elapsedAt(now, 1000) - 7.0f) < 0.01f);
  // Rewinding has a negative rate and never goes below zero.
  assert(apply(now, 0, 1, "2,-8.0,10.0", 0));
  assert(apple_media::elapsedAt(now, 5000) == 0.0f);
  // Malformed values clear the playback state instead of keeping a stale one.
  for (const char *bad : {"", "1", "1,1.0", "7,1.0,2.0", "1,x,2.0", "1,1.0,2.0,9",
                          "1,1.0,-4", "1,nan,2.0"}) {
    apply(now, 0, 1, "1,1.0,3.0", 0);
    assert(now.hasPlaybackInfo);
    apply(now, 0, 1, bad, 0);
    assert(!now.hasPlaybackInfo);
  }
  // Durations must be positive numbers.
  for (const char *bad : {"", "0", "-3", "abc", "12x"}) {
    apply(now, 2, 3, "200");
    apply(now, 2, 3, bad);
    assert(!now.hasDuration);
  }
}

void testSupportedCommands() {
  NowPlaying now;
  const uint8_t spotify[] = {0, 1, 2, 3, 4, 5, 6};
  assert(apple_media::applySupportedCommands(now, spotify, sizeof(spotify)));
  assert(apple_media::supports(now, Command::NextTrack));
  assert(!apple_media::applySupportedCommands(now, spotify, sizeof(spotify)));
  const uint8_t radio[] = {0, 1, 2, 200};
  assert(apple_media::applySupportedCommands(now, radio, sizeof(radio)));
  assert(!apple_media::supports(now, Command::NextTrack));
  assert(apple_media::supports(now, Command::TogglePlayPause));
  assert(apple_media::applySupportedCommands(now, nullptr, 0));
  assert(now.commands == 0);
}

void testLinkStatesExplainThemselves() {
  music_screen::Input input;
  auto model = music_screen::present(input);
  assert(std::strcmp(model.title, "No iPhone") == 0);
  assert(!model.showTransport && !model.showPairAction);

  input.link = Link::NeedsPairing;
  model = music_screen::present(input);
  assert(std::strcmp(model.title, "Pair with iPhone") == 0);
  assert(model.showPairAction && !model.showTransport);

  input.link = Link::Pairing;
  model = music_screen::present(input);
  assert(std::strcmp(model.title, "Confirm on iPhone") == 0);
  assert(!model.showPairAction);

  input.link = Link::Connecting;
  assert(std::strcmp(music_screen::present(input).title, "Connecting") == 0);
  input.link = Link::Unavailable;
  assert(std::strcmp(music_screen::present(input).title, "Music unavailable") == 0);
  input.link = Link::NoTouch;
  model = music_screen::present(input);
  assert(std::strcmp(model.subtitle, "Needs a touch screen") == 0);
  assert(!model.showPairAction && !model.showTransport);
}

void testReadyModel() {
  music_screen::Input input;
  input.link = Link::Ready;
  auto model = music_screen::present(input);
  assert(std::strcmp(model.title, "Nothing playing") == 0);
  assert(model.showTransport && !model.playing && !model.hasProgress);
  assert(!model.canToggle && !model.canNext && !model.canPrevious);

  const uint8_t all[] = {0, 1, 2, 3, 4};
  apple_media::applySupportedCommands(input.now, all, sizeof(all));
  apply(input.now, 0, 0, "Music");
  apply(input.now, 2, 2, "Bicycle Race");
  apply(input.now, 2, 0, "Queen");
  apply(input.now, 2, 3, "181.0");
  apply(input.now, 0, 1, "1,1.0,60.0", 1000);
  input.nowMs = 31500; // 30.5 s later
  model = music_screen::present(input);
  assert(std::strcmp(model.title, "Bicycle Race") == 0);
  assert(std::strcmp(model.subtitle, "Queen") == 0);
  assert(std::strcmp(model.source, "Music") == 0);
  assert(model.playing && model.canToggle && model.canNext && model.canPrevious);
  assert(model.hasProgress && model.elapsedSeconds == 90 &&
         model.durationSeconds == 181 && model.progressPermille == 497);
  assert(music_screen::toggleCommand(input.now) == Command::TogglePlayPause);

  // The model is stable within one second, so the page is not redrawn.
  auto later = input;
  later.nowMs = 31600;
  assert(music_screen::present(later) == model);
  later.nowMs = 32500;
  assert(music_screen::present(later) != model);

  // Without an artist the album stands in.
  apply(input.now, 2, 0, "");
  apply(input.now, 2, 1, "Jazz");
  assert(std::strcmp(music_screen::present(input).subtitle, "Jazz") == 0);

  // A live stream has no duration: no bar, transport still works.
  apply(input.now, 2, 3, "");
  model = music_screen::present(input);
  assert(!model.hasProgress && model.showTransport);

  // A player without a toggle gets the explicit opposite command.
  const uint8_t explicitOnly[] = {0, 1};
  apple_media::applySupportedCommands(input.now, explicitOnly, sizeof(explicitOnly));
  assert(music_screen::toggleCommand(input.now) == Command::Pause);
  apply(input.now, 0, 1, "0,0.0,60.0", 2000);
  assert(music_screen::toggleCommand(input.now) == Command::Play);
  model = music_screen::present(input);
  assert(model.canToggle && !model.playing && !model.canNext);
}

void testTextFoldsToWhatTheFontsCanDraw() {
  char out[96];
  // Every letter of both folded blocks maps to a plain ASCII letter or is
  // dropped: nothing outside ASCII reaches a label.
  for (uint32_t codePoint = 0x80; codePoint <= 0x2100; ++codePoint) {
    char single[2];
    for (const char *form = music_screen::displayForm(codePoint, single);
         *form != '\0'; ++form)
      assert(*form >= 0x20 && *form < 0x7F);
  }
  char single[2];
  assert(std::strcmp(music_screen::displayForm(0x00C9, single), "E") == 0); // É
  assert(std::strcmp(music_screen::displayForm(0x00F1, single), "n") == 0); // ñ
  assert(std::strcmp(music_screen::displayForm(0x00FF, single), "y") == 0); // ÿ
  assert(std::strcmp(music_screen::displayForm(0x0141, single), "L") == 0); // Ł
  assert(std::strcmp(music_screen::displayForm(0x0161, single), "s") == 0); // š
  assert(std::strcmp(music_screen::displayForm(0x017E, single), "z") == 0); // ž
  assert(std::strcmp(music_screen::displayForm(0x017F, single), "s") == 0); // ſ
  assert(std::strcmp(music_screen::displayForm(0x0131, single), "i") == 0); // ı
  assert(std::strcmp(music_screen::displayForm(0x0148, single), "n") == 0); // ň
  assert(std::strcmp(music_screen::displayForm(0x0159, single), "r") == 0); // ř
  assert(std::strcmp(music_screen::displayForm(0x016F, single), "u") == 0); // ů
  assert(std::strcmp(music_screen::displayForm(0x0178, single), "Y") == 0); // Ÿ

  assert(music_screen::copyDisplayText(
      out, "Beyonc\xC3\xA9 \xE2\x80\x93 D\xC3\xA9j\xC3\xA0 Vu"));
  assert(std::strcmp(out, "Beyonce - Deja Vu") == 0);
  assert(music_screen::copyDisplayText(
      out, "F\xC3\xBCr Elise \xE2\x80\x9CStra\xC3\x9F" "e\xE2\x80\x9D\xE2\x80\xA6"));
  assert(std::strcmp(out, "Fur Elise \"Strasse\"...") == 0);
  // Mixed scripts keep the Latin part without a doubled or trailing space.
  assert(music_screen::copyDisplayText(out, "Live \xE6\x97\xA5\xE6\x9C\xAC 2026 \xF0\x9F\x8E\xB5"));
  assert(std::strcmp(out, "Live 2026") == 0);
  // Nothing drawable: the caller is told, so it can substitute a line.
  assert(!music_screen::copyDisplayText(out, "\xE6\x97\xA5\xE6\x9C\xAC"));
  assert(out[0] == '\0');
  assert(music_screen::copyDisplayText(out, ""));

  music_screen::Input input;
  input.link = Link::Ready;
  apply(input.now, 2, 2, "\xE6\x97\xA5\xE6\x9C\xAC");
  apply(input.now, 2, 0, "\xE5\x9D\x82\xE6\x9C\xAC");
  apply(input.now, 2, 1, "Caf\xC3\xA9 del Mar");
  apply(input.now, 0, 0, "Spotify");
  auto model = music_screen::present(input);
  assert(std::strcmp(model.title, "Now playing") == 0);
  assert(std::strcmp(model.subtitle, "Cafe del Mar") == 0);
}

void testClockFormatting() {
  char text[12];
  music_screen::formatClock(text, 0);
  assert(std::strcmp(text, "0:00") == 0);
  music_screen::formatClock(text, 187);
  assert(std::strcmp(text, "3:07") == 0);
  music_screen::formatClock(text, 3765);
  assert(std::strcmp(text, "1:02:45") == 0);
}

} // namespace

int main() {
  testUuidsMatchTheAppleSpecification();
  testEntityUpdatesBuildTheTrack();
  testTextIsBoundedAndClean();
  testPlaybackInfoAndElapsedTime();
  testSupportedCommands();
  testLinkStatesExplainThemselves();
  testReadyModel();
  testTextFoldsToWhatTheFontsCanDraw();
  testClockFormatting();
  std::puts("music presenter tests passed");
  return 0;
}
