"""Execute the firmware's real maneuver retention against a navigation clear."""
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
BLE_SOURCE = (ROOT / "lib" / "ble_navigation" / "ble_navigation.cpp").read_text(
    encoding="utf-8")
BLE_HEADER = (ROOT / "lib" / "ble_navigation" / "ble_navigation.hpp").read_text(
    encoding="utf-8")
BLE_LIBRARY = ROOT / "lib" / "ble_navigation"


def function(source: str, signature: str) -> str:
    start = source.index(signature)
    opening = source.index("{", start)
    depth = 0
    for index in range(opening, len(source)):
        if source[index] == "{":
            depth += 1
        elif source[index] == "}":
            depth -= 1
            if depth == 0:
                return source[start:index + 1]
    raise AssertionError(f"unterminated function: {signature}")


class NavigationIdleClearTests(unittest.TestCase):
    def test_canonical_idle_maneuver_ends_the_navigation_session(self):
        # A navigation clear is an empty route plus "1|0|Navigation idle"
        # (docs/ble-protocol.md). The route member applies later on the UI task
        # while the maneuver member applies on the host task, so the clear must
        # hold in either order. Stored as live guidance, the idle maneuver made
        # course-up Map + Navigation defer every frame while stationary.
        navigation_data = re.search(r"^struct NavigationData \{.*?^\};$",
                                    BLE_HEADER, re.M | re.S).group(0)
        constants = "\n".join(re.findall(
            r"^static constexpr char kNavigationIdlePacket\[\] = \"[^\"]*\";$",
            BLE_SOURCE, re.M))
        fixture = r'''
#include <cassert>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <string>
#include "navigation_instruction_packet.hpp"
#define FIRMWARE_DIAGNOSTICS 0
static uint32_t millis() { return 0; }
struct SerialStub {
  void println(const char *) {}
  template <typename... Arguments> void printf(const char *, Arguments...) {}
} Serial;
namespace ui_scheduler {
enum class WakeReason { Ble };
static void notify(WakeReason) {}
}
namespace ride_diagnostics {
enum class Level { Info, Warning };
static bool record(Level, const char *, const char *, const char *) { return true; }
}
@NAVIGATION_DATA@
namespace runtime_ownership {
struct CriticalSection {};
template <typename T, typename Lock> class Snapshot {
public:
  T read() const { return value_; }
  template <typename F> void update(F fn) { fn(value_); }
  template <typename F> void updateWith(F fn) { fn(value_); }
  void publish(const T &next) { value_ = next; }
private:
  T value_{};
};
}
struct BLEDebugStats { bool currentManeuver = false; };
static runtime_ownership::Snapshot<BLEDebugStats,
                                   runtime_ownership::CriticalSection> bleDebugStats;
static runtime_ownership::Snapshot<NavigationData,
                                   runtime_ownership::CriticalSection> currentNavData;
''' + constants + "\n" + "\n".join((
            function(BLE_SOURCE, "static void clearCurrentNavigationData()"),
            function(BLE_SOURCE, "bool hasCurrentNavigationData()"),
            function(BLE_SOURCE, "static void parseNavigationData(const std::string &data)"),
        )) + r'''
int main() {
  parseNavigationData("3|120|Turn left onto Main Street");
  assert(hasCurrentNavigationData() && bleDebugStats.read().currentManeuver);
  // Route member first, then the idle maneuver.
  clearCurrentNavigationData();
  parseNavigationData("1|0|Navigation idle");
  assert(!hasCurrentNavigationData() && !bleDebugStats.read().currentManeuver);
  // The idle maneuver first, then the deferred route member.
  parseNavigationData("3|120|Turn left onto Main Street");
  parseNavigationData("1|0|Navigation idle");
  clearCurrentNavigationData();
  assert(!hasCurrentNavigationData() && !bleDebugStats.read().currentManeuver);
  // The idle maneuver alone also ends a live maneuver.
  parseNavigationData("3|120|Turn left onto Main Street");
  parseNavigationData("1|0|Navigation idle");
  assert(!hasCurrentNavigationData() && !bleDebugStats.read().currentManeuver);
  // Only the exact canonical packet clears: a real 0 m maneuver stays live.
  parseNavigationData("5|0|Arrived at destination");
  assert(hasCurrentNavigationData() && bleDebugStats.read().currentManeuver);
  parseNavigationData("1|0|Navigation idle ahead");
  assert(hasCurrentNavigationData() && bleDebugStats.read().currentManeuver);

  // The action and the street arrive as two parts (0x1F between them).
  parseNavigationData(std::string("3|120|Turn left\x1FMain Street"));
  NavigationData parts = currentNavData.read();
  assert(parts.iconID == 3 && parts.distance == 120);
  assert(std::strcmp(parts.action, "Turn left") == 0);
  assert(std::strcmp(parts.street, "Main Street") == 0);
  // No separator: the whole text is the action, drawn as it came.
  parseNavigationData("2|80|Turn left onto Main Street");
  parts = currentNavData.read();
  assert(std::strcmp(parts.action, "Turn left onto Main Street") == 0);
  assert(parts.street[0] == '\0');
  // A street-only packet still counts as live guidance.
  parseNavigationData(std::string("3|0|\x1F" "Main Street"));
  assert(hasCurrentNavigationData() && bleDebugStats.read().currentManeuver);
  // Each part keeps at most 120 bytes and never half a letter: 59 "ä" are
  // 118 bytes, and the 60th would end at byte 120 but the 61st would not.
  std::string long_street;
  for (int i = 0; i < 61; ++i) long_street += "\xC3\xA4";
  parseNavigationData("3|10|Turn right\x1F" + long_street);
  parts = currentNavData.read();
  assert(std::strlen(parts.street) == 120);
  std::string long_action = "x" + long_street;
  parseNavigationData("3|10|" + long_action + "\x1FStreet");
  parts = currentNavData.read();
  assert(std::strlen(parts.action) == 119);
  assert((static_cast<unsigned char>(parts.action[118]) & 0xC0) == 0x80);
  assert(std::strcmp(parts.street, "Street") == 0);
  // A second separator or a line break ends the part it is in.
  parseNavigationData(std::string("3|10|Keep left\x1F" "A 100\x1F" "extra"));
  parts = currentNavData.read();
  assert(std::strcmp(parts.street, "A 100") == 0);
  parseNavigationData(std::string("3|10|Keep\nleft"));
  parts = currentNavData.read();
  assert(std::strcmp(parts.action, "Keep") == 0);
  // Distinct roundabout exits stay distinct.
  parseNavigationData(std::string("6|50|Take the 2nd exit\x1F" "Ring Road"));
  const NavigationData second = currentNavData.read();
  parseNavigationData(std::string("6|50|Take the 3rd exit\x1F" "Ring Road"));
  const NavigationData third = currentNavData.read();
  assert(std::strcmp(second.action, third.action) != 0);

  // The Navigation screen draws the street on its own line, with no word
  // between: "Turn left onto Main Street" was "Turn left\nonto\nMain Street".
  char lines[2 * navigation_instruction_packet::kPartBytes + 2];
  navigation_instruction_packet::lines("Turn left", "Main Street", lines,
                                       sizeof(lines));
  assert(std::strcmp(lines, "Turn left\nMain Street") == 0);
  navigation_instruction_packet::lines("Turn left onto Main Street", "", lines,
                                       sizeof(lines));
  assert(std::strcmp(lines, "Turn left onto Main Street") == 0);
  navigation_instruction_packet::lines("", "Main Street", lines, sizeof(lines));
  assert(std::strcmp(lines, "Main Street") == 0);
  navigation_instruction_packet::lines(nullptr, nullptr, lines, sizeof(lines));
  assert(lines[0] == '\0');
  // Two full parts and the line break fit the screen's buffer.
  const std::string fullAction(120, 'a'), fullStreet(120, 'b');
  navigation_instruction_packet::lines(fullAction.c_str(), fullStreet.c_str(),
                                       lines, sizeof(lines));
  assert(std::strlen(lines) == 241);
}
'''
        with tempfile.TemporaryDirectory(prefix="navigation-idle-clear-") as temporary:
            path = Path(temporary)
            (path / "test.cpp").write_text(
                fixture.replace("@NAVIGATION_DATA@", navigation_data), encoding="utf-8")
            subprocess.run([shutil.which("c++"), "-std=c++17", "-I", str(BLE_LIBRARY),
                            str(path / "test.cpp"), "-o", str(path / "test")],
                           check=True)
            subprocess.run([str(path / "test")], check=True)


if __name__ == "__main__":
    unittest.main()
