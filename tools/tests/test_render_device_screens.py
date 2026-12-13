"""Fast host tests for esp32/tools/render_device_screens.py staging.

Verifies the isolated scratch mirror and include search path without building
LVGL. Full pixel rendering runs in the separate device-screens-render check.
"""
from __future__ import annotations

import importlib.util
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
ESP32_ROOT = ROOT / "esp32"


def load_renderer():
    spec = importlib.util.spec_from_file_location(
        "render_device_screens", ESP32_ROOT / "tools/render_device_screens.py"
    )
    module = importlib.util.module_from_spec(spec)
    assert spec.loader is not None
    spec.loader.exec_module(module)
    return module


class RenderDeviceScreensMirrorTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.renderer = load_renderer()

    def test_mirror_stages_real_include_headers_and_preserves_shadows(self):
        with tempfile.TemporaryDirectory() as temporary:
            tree = Path(temporary) / "esp32"
            self.renderer.mirror(tree)

            protocol = tree / "lib/ble_navigation/screen_configuration_protocol.hpp"
            profile = protocol.parent / "../../include/ble_profile.h"
            self.assertTrue(profile.samefile(ESP32_ROOT / "include/ble_profile.h"))
            self.assertFalse((tree / "tools/device_screen_render/shadow").exists())
            shadow = ESP32_ROOT / "tools/device_screen_render/shadow"
            for relative in ("lib/tft/tft.hpp", "lib/storage/storage.hpp"):
                staged = tree / relative
                self.assertTrue(staged.is_symlink())
                self.assertEqual(staged.resolve(), (shadow / relative).resolve())

    @unittest.skipUnless(shutil.which("g++"), "g++ is required for header syntax check")
    def test_mirrored_headers_compile_without_lvgl_for_every_panel(self):
        probe_source = """
#include <hal.hpp>
#ifdef I2C_SDA_PIN
#error "Expected harness stand-in hal.hpp to take precedence over esp32/include/hal.hpp"
#endif
#include "board_traits.hpp"
#include "screen_configuration_protocol.hpp"
static_assert(BICINO_TWO_LINK == 0, "default render flags keep two-link disabled");
static_assert(!screen_configuration_protocol::MUSIC_SCREEN_ENABLED,
              "default render flags keep MUSIC_SCREEN_ENABLED false");
static_assert(board_traits::width > 0 && board_traits::height > 0);
"""
        with tempfile.TemporaryDirectory() as temporary:
            tree = Path(temporary) / "esp32"
            self.renderer.mirror(tree)
            include_args = [
                f"-I{tree / folder}" for folder in self.renderer.INCLUDE_FOLDERS
            ]
            for panel, (board, _, _, _) in self.renderer.PANELS.items():
                with self.subTest(panel=panel, board=board):
                    result = subprocess.run(
                        ["g++", "-std=c++17", f"-D{board}", *include_args,
                         "-fsyntax-only", "-x", "c++", "-"],
                        input=probe_source, text=True, capture_output=True,
                    )
                    self.assertEqual(result.returncode, 0, result.stderr)


if __name__ == "__main__":
    unittest.main()
