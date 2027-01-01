#!/usr/bin/env python3

import configparser
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path


project_dir = Path(__file__).resolve().parents[2]
repo_root = project_dir.parent
sys.path.insert(0, str(project_dir / "tools"))
import partition_layouts  # noqa: E402
config = configparser.ConfigParser(interpolation=None)
config.read(project_dir / "platformio.ini")


def inherited_option(section: str, option: str) -> str:
    """Resolve the single-parent PlatformIO inheritance used by this file."""
    visited: set[str] = set()
    current = section
    while current:
        assert current not in visited, f"cyclic PlatformIO inheritance at {current}"
        visited.add(current)
        if config.has_option(current, option):
            return re.sub(
                r"\$\{([^.}]+)\.([^}]+)\}",
                lambda match: inherited_option(match[1], match[2]),
                config.get(current, option),
            )
        current = config.get(current, "extends", fallback="").strip()
    raise AssertionError(f"{section} does not resolve {option}")


prebuild_source = (project_dir / "prebuild.py").read_text()
for section in config.sections():
    if section.startswith(("env:WAVESHARE_AMOLED_", "env:WAVESHARE_EPAPER_")):
        sdk = inherited_option(section, "custom_sdkconfig")
        assert "CONFIG_APP_COMPILE_TIME_DATE=n" in sdk, section
        assert "CONFIG_BOOTLOADER_COMPILE_TIME_DATE=n" in sdk, section
        ipc_sizes = re.findall(r"^CONFIG_ESP_IPC_TASK_STACK_SIZE=(\d+)$", sdk, re.M)
        assert ipc_sizes == ["1536"], (section, ipc_sizes)
main_source = (project_dir / "src/main.cpp").read_text()
main_screen_source = (project_dir / "lib/gui/src/mainScr.cpp").read_text()
maps_source = (project_dir / "lib/maps/src/maps.cpp").read_text()
assert '#include "ipc_stack_budget.hpp"' in main_source
# Exercise effective SDK values, including the failing pinned-Arduino value
# and the S3 default that leaves too little reserve on the observed crash path.
# The budget no longer depends on a board macro: every image is a Waveshare
# board, so a translation unit without one is held to the same floor.
compiler = shutil.which("c++") or shutil.which("g++")
assert compiler, "a C++ compiler is required for the effective IPC config gate"
with tempfile.TemporaryDirectory() as temporary:
    stub_dir = Path(temporary)
    for board in ("WAVESHARE_AMOLED_175", "WAVESHARE_AMOLED_206",
                  "WAVESHARE_EPAPER_397", "NO_BOARD_MACRO"):
        for size in (None, 1024, 1280, 1536, 2048):
            (stub_dir / "sdkconfig.h").write_text(
                "" if size is None else f"#define CONFIG_ESP_IPC_TASK_STACK_SIZE {size}\n"
            )
            result = subprocess.run(
                [compiler, "-std=c++17", "-fsyntax-only", "-x", "c++",
                 f"-D{board}", "-I", str(stub_dir), "-I", str(project_dir / "include"), "-"],
                input='#include "ipc_stack_budget.hpp"\n', text=True, capture_output=True,
            )
            accepted = size is not None and size >= 1536
            assert (result.returncode == 0) == accepted, (board, size, result.stderr)
            if not accepted:
                assert "Waveshare Bluetooth IPC stack requires" in result.stderr
lv_conf_source = (project_dir / "lib/lvgl/lv_conf.h").read_text()

# External BSS is used before setup(). Reject a core that only initializes
# PSRAM later in Arduino, or silently expands the placement attribute away.
external_bss_requirements = (
    "CONFIG_SPIRAM_BOOT_HW_INIT", "CONFIG_SPIRAM_BOOT_INIT",
    "CONFIG_SPIRAM_MEMTEST", "CONFIG_SPIRAM_ALLOW_BSS_SEG_EXTERNAL_MEMORY",
)
for environment in config.sections():
    if environment.startswith(("env:WAVESHARE_AMOLED_", "env:WAVESHARE_EPAPER_")):
        sdkconfig = inherited_option(environment, "custom_sdkconfig")
        for requirement in external_bss_requirements:
            assert requirement + "=y" in sdkconfig, (environment, requirement)

with tempfile.TemporaryDirectory(prefix="task-data-placement-") as temporary:
    stub_dir = Path(temporary)
    # Portable stand-in for the SDK attribute; the final target ELF, not this
    # host compiler, proves external placement. Check forwarding and defaults.
    (stub_dir / "esp_attr.h").write_text(
        '#define EXT_RAM_BSS_ATTR __attribute__((aligned(64)))\n'
    )
    source = '''
#include "task_data_placement.hpp"
#include "startup_constructed.hpp"
#include <cstdint>
struct State { unsigned zero = 0; unsigned sentinel = 255; };
static BICINO_TASK_DATA StartupConstructed<State> state;
int main() {
  return state.value.zero != 0 || state.value.sentinel != 255 ||
         reinterpret_cast<std::uintptr_t>(&state) % 64 != 0;
}
'''
    for board in ("WAVESHARE_AMOLED_175", "WAVESHARE_AMOLED_206", "WAVESHARE_EPAPER_397"):
        for missing in (None, *external_bss_requirements):
            (stub_dir / "sdkconfig.h").write_text("".join(
                f"#define {name} {int(name != missing)}\n"
                for name in external_bss_requirements
            ))
            executable = stub_dir / "placement"
            result = subprocess.run(
                [compiler, "-std=c++17", "-DESP_PLATFORM", f"-D{board}",
                 "-I", str(stub_dir), "-I", str(project_dir / "lib/utils/src"),
                 "-x", "c++", "-", "-o", str(executable)],
                input=source, text=True, capture_output=True,
            )
            assert (result.returncode == 0) == (missing is None), (
                board, missing, result.stderr
            )
            if missing is None:
                subprocess.run([str(executable)], check=True)
            else:
                assert "boot-initialized external BSS" in result.stderr

assert "-DBUILD_PROFILE=" in prebuild_source
assert "OPEN_BIKE_EXPECTED_GIT_SHA" in prebuild_source
assert "SOURCE_DATE_EPOCH" in prebuild_source
assert "build_timestamp_from_source_date_epoch" in prebuild_source
assert 'git_sha = f"unverified-{detected_git_sha}"' in prebuild_source
assert "Waveshare firmware builds must use tools/build_firmware.py" in prebuild_source
assert "#define LV_FONT_MONTSERRAT_42 0" in lv_conf_source
# The e-paper navigation policy is reached only through the e-paper family
# files, each gated as a whole; the shared main-screen and map sources name
# neither the policy nor a board.
epaper_include_block = r"#if defined\(WAVESHARE_EPAPER_397\)(?:(?!#endif).)*epaperNavigationPolicy\.hpp"
for family_source in (
    (project_dir / "lib/gui/src/mapSchedulerEpaper.cpp").read_text(),
    (project_dir / "lib/maps/src/mapCameraEpaper.cpp").read_text(),
):
    assert re.search(epaper_include_block, family_source, re.DOTALL)
for shared_source in (main_screen_source, maps_source):
    assert "epaperNavigationPolicy.hpp" not in shared_source
    assert "WAVESHARE_EPAPER_397" not in shared_source
# Stale #line overrides would misnumber every later AMOLED log and assertion.
for source in (main_screen_source, maps_source):
    assert not re.search(r"^\s*#line\b", source, re.M)
for gui_source_path in (project_dir / "lib/gui/src").glob("*.[ch]pp"):
    assert "&lv_font_montserrat_42" not in gui_source_path.read_text(), (
        f"{gui_source_path.name} restores the unused 72 KiB Montserrat 42 asset"
    )
assert 'env.subst("$PROJECT_LIBDEPS_DIR")' in prebuild_source
assert '".pio/libdeps/" + flavor' not in prebuild_source
assert "def record_link_start(target, source, env):" in prebuild_source
assert "def record_link_finish(target, source, env):" in prebuild_source
assert main_source.index("recoverInterruptedActivation()") < main_source.index(
    "ride_diagnostics::startWriter()"
)
assert main_source.index("std::fflush(stdout)") < main_source.index(
    'bleNavServer.init("Bicino")'
)
# One SYS heartbeat: the legacy-board variant went with the membership guards (M2).
assert main_source.count("heap8=%lu/%lu dma=%lu/%lu") == 1

waveshare_sdkconfig = config.get("waveshare_common", "custom_sdkconfig")
qualification_sdkconfig = inherited_option(
    "env:WAVESHARE_AMOLED_175_LIFECYCLE_QUALIFICATION", "custom_sdkconfig")
assert "CONFIG_BT_NIMBLE_MEM_ALLOC_MODE_INTERNAL=n" in qualification_sdkconfig
assert "CONFIG_BT_NIMBLE_MEM_ALLOC_MODE_EXTERNAL=y" in qualification_sdkconfig
assert "CONFIG_BT_NIMBLE_HOST_TASK_STACK_SIZE=8192" in qualification_sdkconfig
assert "CONFIG_SPIRAM_MALLOC_RESERVE_INTERNAL=98304" in qualification_sdkconfig
assert qualification_sdkconfig == inherited_option(
    "env:WAVESHARE_AMOLED_175_PRODUCTION", "custom_sdkconfig")
assert "CONFIG_BT_NIMBLE_MEM_ALLOC_MODE_EXTERNAL=y" not in inherited_option(
    "env:WAVESHARE_AMOLED_206_PRODUCTION", "custom_sdkconfig")
assert "CONFIG_PM_ENABLE=y" in waveshare_sdkconfig
assert "CONFIG_PM_DFS_INIT_AUTO=n" in waveshare_sdkconfig
assert "CONFIG_PM_PROFILING=n" in waveshare_sdkconfig
assert "CONFIG_FREERTOS_USE_TICKLESS_IDLE=n" in waveshare_sdkconfig
assert "CONFIG_ARDUINO_LOOP_STACK_SIZE=16384" in waveshare_sdkconfig
assert "CONFIG_BT_NIMBLE_HOST_TASK_STACK_SIZE=8192" in waveshare_sdkconfig
assert "CONFIG_SPIRAM_MALLOC_RESERVE_INTERNAL=98304" in waveshare_sdkconfig
assert "CONFIG_SPIRAM_MALLOC_ALWAYSINTERNAL" not in waveshare_sdkconfig
assert "CONFIG_MBEDTLS_INTERNAL_MEM_ALLOC=n" in waveshare_sdkconfig
assert "CONFIG_MBEDTLS_EXTERNAL_MEM_ALLOC=n" in waveshare_sdkconfig
assert "CONFIG_MBEDTLS_DEFAULT_MEM_ALLOC=y" in waveshare_sdkconfig
assert "CONFIG_MBEDTLS_CUSTOM_MEM_ALLOC=n" in waveshare_sdkconfig
assert "CONFIG_MBEDTLS_ASYMMETRIC_CONTENT_LEN=y" in waveshare_sdkconfig
assert "CONFIG_MBEDTLS_SSL_IN_CONTENT_LEN=16384" in waveshare_sdkconfig
assert "CONFIG_MBEDTLS_SSL_OUT_CONTENT_LEN=4096" in waveshare_sdkconfig
assert "CONFIG_MBEDTLS_SSL_PROTO_DTLS=n" in waveshare_sdkconfig
assert "CONFIG_MBEDTLS_DYNAMIC_BUFFER=y" in waveshare_sdkconfig
assert "CONFIG_MBEDTLS_DYNAMIC_FREE_CONFIG_DATA" not in waveshare_sdkconfig
assert "CONFIG_MBEDTLS_DYNAMIC_FREE_CA_CERT" not in waveshare_sdkconfig
assert "CONFIG_MBEDTLS_SSL_MAX_CONTENT_LEN" not in waveshare_sdkconfig
# No profile has a PPP consumer; the Arduino default would link lwIP PPP.
assert "CONFIG_LWIP_PPP_SUPPORT=n" in waveshare_sdkconfig
# Nothing routes between the access point and another network either.
assert "CONFIG_LWIP_IP_FORWARD=n" in waveshare_sdkconfig
assert "CONFIG_LWIP_IPV6=n" in waveshare_sdkconfig
assert "CONFIG_LWIP_IPV4_NAPT=n" in waveshare_sdkconfig


def assert_upload_receive_window(sdkconfig: str, context: str) -> None:
    """The upload window must fit the driver's buffers and lwIP's mailbox."""
    def value(name: str) -> int:
        return int(re.search(rf"^\s*{name}=(\d+)$", sdkconfig, re.MULTILINE).group(1))

    segments, remainder = divmod(value("CONFIG_LWIP_TCP_WND_DEFAULT"), 1436)
    assert remainder == 0 and segments == 22, context
    assert value("CONFIG_LWIP_TCP_RECVMBOX_SIZE") >= segments + 2, context
    wifi_runtime = (project_dir / "lib/firmware_update/device_wifi_runtime.cpp").read_text(
        encoding="utf-8")
    dynamic = int(re.search(r"dynamic_rx_buf_num = (\d+);", wifi_runtime).group(1))
    assert dynamic >= segments + 8, context


assert_upload_receive_window(waveshare_sdkconfig, "waveshare_common")


# Production-slot profiles (both *_PRODUCTION environments and everything that
# extends them) compile ESP_LOGx out; every other profile keeps the Arduino
# default so diagnostics serial output is unchanged.
def extends_production(section: str) -> bool:
    current = section
    seen: set[str] = set()
    while current and current not in seen:
        seen.add(current)
        if current.endswith("_PRODUCTION"):
            return True
        current = config.get(current, "extends", fallback="").strip()
    return False


assert "CONFIG_LOG_DEFAULT_LEVEL" not in waveshare_sdkconfig
production_log_profiles = {
    section for section in config.sections()
    if section.startswith("env:WAVESHARE_AMOLED_") and extends_production(section)
}
assert {
    "env:WAVESHARE_AMOLED_175_PRODUCTION",
    "env:WAVESHARE_AMOLED_206_PRODUCTION",
    "env:WAVESHARE_AMOLED_175_LIFECYCLE_QUALIFICATION",
    "env:WAVESHARE_AMOLED_206_LIFECYCLE_QUALIFICATION",
    "env:WAVESHARE_AMOLED_175_PERSONAL",
    "env:WAVESHARE_AMOLED_175_POI_LIFECYCLE_QUALIFICATION",
    "env:WAVESHARE_AMOLED_175_USB_RECOVERY_VALIDATION",
} <= production_log_profiles
for section in config.sections():
    if not section.startswith("env:WAVESHARE_AMOLED_"):
        continue
    sdk = inherited_option(section, "custom_sdkconfig")
    assert_upload_receive_window(sdk, section)
    if section in production_log_profiles:
        # The Arduino default member must be switched off explicitly, or the
        # choice keeps CONFIG_LOG_DEFAULT_LEVEL=1 (measured: identical image).
        assert "CONFIG_LOG_DEFAULT_LEVEL_ERROR=n" in sdk, section
        assert "CONFIG_LOG_DEFAULT_LEVEL_NONE=y" in sdk, section
        assert "CONFIG_LOG_MAXIMUM_EQUALS_DEFAULT=y" in sdk, section
        # The production list extends the shared Waveshare settings.
        assert "CONFIG_LWIP_PPP_SUPPORT=n" in sdk, section
        assert "CONFIG_LWIP_IP_FORWARD=n" in sdk, section
        assert "CONFIG_LWIP_IPV6=n" in sdk, section
        assert "CONFIG_LWIP_IPV4_NAPT=n" in sdk, section
        assert "CONFIG_APP_COMPILE_TIME_DATE=n" in sdk, section
    else:
        assert "CONFIG_LOG_DEFAULT_LEVEL" not in sdk, section
waveshare_unflags = config.get("waveshare_common", "build_unflags")
assert "-Wl,--wrap=log_printf" in waveshare_unflags
waveshare_flags = config.get("waveshare_common", "build_flags")
expected_dynamic_tls_wrappers = {
    "mbedtls_ssl_write_client_hello",
    "mbedtls_ssl_handshake_client_step",
    "mbedtls_ssl_tls13_handshake_client_step",
    "mbedtls_ssl_handshake_server_step",
    "mbedtls_ssl_read",
    "mbedtls_ssl_write",
    "mbedtls_ssl_session_reset",
    "mbedtls_ssl_free",
    "mbedtls_ssl_setup",
    "mbedtls_ssl_send_alert_message",
    "mbedtls_ssl_close_notify",
}
waveshare_flag_lines = {line.strip() for line in waveshare_flags.splitlines()}
for wrapper in expected_dynamic_tls_wrappers:
    assert f"-Wl,--wrap={wrapper}" in waveshare_flag_lines
assert sum(
    line.startswith("-Wl,--wrap=mbedtls_ssl_") for line in waveshare_flag_lines
) == len(expected_dynamic_tls_wrappers)
assert "-DDEBUG=1" not in waveshare_flags
assert "-DCORE_DEBUG_LEVEL=" not in waveshare_flags
assert "-DFIRMWARE_DIAGNOSTICS=" not in waveshare_flags
assert "-DARDUINO_USB_CDC_ON_BOOT=" not in waveshare_flags
assert "-DBLE_RADIO_CHARACTERIZATION=1" not in waveshare_flags
assert "-DBLE_TX_POWER_DBM=" not in waveshare_flags
assert "-DAUTOMATIC_LIGHT_SLEEP_EXPERIMENT=1" not in waveshare_flags
assert "-DMAP_STREAM_DEVELOPMENT_TRUST=1" not in waveshare_flags
# The variant's RGB_BUILTIN digitalWrite hook would link the RMT driver.
assert "-DESP32_ARDUINO_NO_RGB_BUILTIN" in waveshare_flag_lines
waveshare_dependencies = inherited_option("waveshare_common", "lib_deps")
assert waveshare_dependencies.count("https://github.com/jgauchia/NeoGPS.git") == 1
assert (
    "https://github.com/jgauchia/NeoGPS.git#"
    "43c47665f3f8a1b809d809d9f685b376edd40238"
) in waveshare_dependencies
gfx_pin = (
    "https://github.com/moononournation/Arduino_GFX.git#"
    "00dcd6842c4fe10026468dee83511a4e8bfff50a"
)
for section in ("waveshare_common", "env:WAVESHARE_AMOLED_206_VENDOR_HELLO"):
    specs = inherited_option(section, "lib_deps").splitlines()
    assert [s.strip() for s in specs if "moononournation/" in s] == [gfx_pin], section
assert "h2zero/NimBLE-Arduino@1.4.3" in waveshare_dependencies
assert "bblanchon/ArduinoJson@7.4.3" in waveshare_dependencies
assert "^" not in waveshare_dependencies

diagnostic_profiles = {
    "env:WAVESHARE_AMOLED_175": (
        "waveshare_amoled_175_base",
        "WAVESHARE_AMOLED_175",
    ),
    "env:WAVESHARE_AMOLED_206": (
        "waveshare_amoled_206_base",
        "WAVESHARE_AMOLED_206",
    ),
}

# The new board shares the locked runtime, not either AMOLED electrical policy.
assert config.get("waveshare_amoled_common", "extends") == "waveshare_common"
epaper_base = "waveshare_epaper_397_base"
assert config.get(epaper_base, "extends") == "waveshare_common"
epaper_flags = config.get(epaper_base, "build_flags")
assert "-DWAVESHARE_EPAPER_397" in epaper_flags
# DISABLE_TOUCH is a retired macro (test_board_macro_confinement.py); the e-paper
# board data says it has no touch controller instead.
assert "DISABLE_TOUCH" not in epaper_flags
assert "-DPERSISTENT_RIDE_DIAGNOSTICS=1" in epaper_flags
for suffix in (
    "",
    "_DISPLAY_TEST",
    "_POWER_METRICS",
    "_IMU_DIAGNOSTICS",
    "_LIGHT_SLEEP",
    "_PRODUCTION",
):
    environment = "env:WAVESHARE_EPAPER_397" + suffix
    assert inherited_option(environment, "custom_firmware_target") == "WAVESHARE_EPAPER_397"
    expected_partition = "partitions.csv" if suffix == "_PRODUCTION" else "partitions_remote_debug.csv"
    assert inherited_option(environment, "board_build.partitions") == expected_partition
    assert "WAVESHARE_AMOLED" not in config.get(environment, "build_flags")
assert "-DEPAPER_DISPLAY_TEST=1" in config.get("env:WAVESHARE_EPAPER_397_DISPLAY_TEST", "build_flags")
assert "-DPOWER_METRICS=1" in config.get(
    "env:WAVESHARE_EPAPER_397_POWER_METRICS", "build_flags"
)
epaper_sensor_flags = config.get(
    "env:WAVESHARE_EPAPER_397_IMU_DIAGNOSTICS", "build_flags"
)
assert "-DWAVESHARE_IMU_DIAGNOSTICS=1" in epaper_sensor_flags
assert "-DWAVESHARE_SHTC3_DIAGNOSTICS=1" in epaper_sensor_flags
epaper_light_sleep = "env:WAVESHARE_EPAPER_397_LIGHT_SLEEP"
assert "-DAUTOMATIC_LIGHT_SLEEP_EXPERIMENT=1" in config.get(
    epaper_light_sleep, "build_flags"
)
# The light-sleep image restates the SDK list. It must differ from the shared
# contract only by tickless idle and its callbacks, never by drifting behind.
epaper_light_sleep_sdkconfig = config.get(epaper_light_sleep, "custom_sdkconfig")
shared_sdk_lines = {
    line.strip() for line in waveshare_sdkconfig.splitlines()
    if line.strip() and not line.strip().startswith(";")
}
light_sleep_lines = {
    line.strip() for line in epaper_light_sleep_sdkconfig.splitlines()
    if line.strip() and not line.strip().startswith(";")
}
assert light_sleep_lines - shared_sdk_lines == {
    "CONFIG_FREERTOS_USE_TICKLESS_IDLE=y",
    "CONFIG_PM_LIGHT_SLEEP_CALLBACKS=y",
}, light_sleep_lines - shared_sdk_lines
assert shared_sdk_lines - light_sleep_lines == {
    "CONFIG_FREERTOS_USE_TICKLESS_IDLE=n",
}, shared_sdk_lines - light_sleep_lines
assert "-DEPAPER_DISPLAY_TEST" not in config.get("env:WAVESHARE_EPAPER_397_PRODUCTION", "build_flags")
assert "-DPOWER_METRICS" not in config.get(
    "env:WAVESHARE_EPAPER_397_PRODUCTION", "build_flags"
)
assert "-DAUTOMATIC_LIGHT_SLEEP_EXPERIMENT" not in config.get(
    "env:WAVESHARE_EPAPER_397_PRODUCTION", "build_flags"
)
assert "-DARDUINO_USB_CDC_ON_BOOT=0" in config.get("env:WAVESHARE_EPAPER_397_PRODUCTION", "build_flags")
# The GNSS 1.75 variant shares the 1.75 electrical and SDK policy under its
# own target: it defines the 1.75 board macro (every 1.75 gate applies) and
# its own variant macro, which selects its board file.
gnss_base = "waveshare_amoled_175_gnss_base"
assert config.get(gnss_base, "extends") == "waveshare_amoled_common"
assert config.get(gnss_base, "custom_firmware_target") == "WAVESHARE_AMOLED_175_GNSS"
assert "${waveshare_amoled_175_base.custom_sdkconfig}" in config.get(gnss_base, "custom_sdkconfig")
gnss_flags = config.get(gnss_base, "build_flags")
assert "-DWAVESHARE_AMOLED_175_GNSS" in gnss_flags
assert "-DWAVESHARE_AMOLED_175\n" in gnss_flags
assert "waveshare_amoled_175_base.build_flags" not in gnss_flags
assert "-DPERSISTENT_RIDE_DIAGNOSTICS=1" in gnss_flags
for suffix in ("", "_REMOTE_DEBUG", "_PRODUCTION"):
    environment = "env:WAVESHARE_AMOLED_175_GNSS" + suffix
    assert inherited_option(environment, "custom_firmware_target") == "WAVESHARE_AMOLED_175_GNSS"
    expected_partition = "partitions.csv" if suffix == "_PRODUCTION" else "partitions_remote_debug.csv"
    assert inherited_option(environment, "board_build.partitions") == expected_partition
    flags = config.get(environment, "build_flags")
    assert "waveshare_amoled_175_base.build_flags" not in flags
    assert "gnss_base.build_flags" in flags or "WAVESHARE_AMOLED_175_GNSS.build_flags" in flags
gnss_remote_debug = config.get("env:WAVESHARE_AMOLED_175_GNSS_REMOTE_DEBUG", "build_flags")
assert "-DDEVICE_REMOTE_DEBUG=1" in gnss_remote_debug
assert "-DMAP_STREAM_DEVELOPMENT_TRUST=1" in gnss_remote_debug
gnss_production = config.get("env:WAVESHARE_AMOLED_175_GNSS_PRODUCTION", "build_flags")
assert "-DARDUINO_USB_CDC_ON_BOOT=0" in gnss_production
assert "-DFIRMWARE_DIAGNOSTICS=0" in gnss_production
assert "-DDEVICE_REMOTE_DEBUG" not in gnss_production
for environment, (base, board_define) in diagnostic_profiles.items():
    assert config.get(environment, "extends") == base
    assert inherited_option(environment, "custom_firmware_target") == board_define
    base_flags = config.get(base, "build_flags")
    assert f"-D{board_define}" in base_flags
    flags = config.get(environment, "build_flags")
    assert f"${{{base}.build_flags}}" in flags
    assert "-DCORE_DEBUG_LEVEL=2" in flags
    assert "-DFIRMWARE_DIAGNOSTICS=1" in flags
    assert "-DARDUINO_USB_CDC_ON_BOOT=1" in flags
    assert "-DRIDE_AUTOMATION_SHADOW=1" in flags
    assert "-DMAP_STABLE_CAMERA=1" in flags
    assert "-DRIDE_AUTOMATION_INTERNAL_CONTROL=1" in flags
    assert "-DDETAILED_RIDE_DIAGNOSTICS=1" in flags
    assert "-DRIDE_AUTOMATION_TRACE=1" in flags
    assert "-DRIDE_AUTOMATION_AUTOMATIC_START=1" not in flags
    assert "-DMAP_STREAM_DEVELOPMENT_TRUST=1" not in flags
    assert (
        inherited_option(environment, "board_build.partitions")
        == "partitions_remote_debug.csv"
    )

assert "-DWAVESHARE_206_FORCE_AXP_DISPLAY=1" in config.get(
    "waveshare_amoled_206_base", "build_flags"
)
assert "-DWAVESHARE_206_FORCE_AXP_DISPLAY" not in config.get(
    "waveshare_amoled_175_base", "build_flags"
)

expected_targets = {
    "env:WAVESHARE_AMOLED_175_PRODUCTION": "WAVESHARE_AMOLED_175",
    "env:WAVESHARE_AMOLED_206_PRODUCTION": "WAVESHARE_AMOLED_206",
}

media_hooks = {
    "-DBICINO_MEDIA_HOOKS=1",
    "-Wl,--wrap=ble_gap_enc_event",
    "-Wl,--wrap=ble_gap_repeat_pairing_event",
    "-Wl,--wrap=ble_store_write_our_sec",
    "-Wl,--wrap=ble_store_write_peer_sec",
}
for environment in ("env:WAVESHARE_AMOLED_175_GNSS_PRODUCTION", "env:WAVESHARE_EPAPER_397_PRODUCTION"):
    assert media_hooks.isdisjoint(inherited_option(environment, "build_flags").split()), environment

for environment, target in expected_targets.items():
    assert media_hooks.issubset(inherited_option(environment, "build_flags").split()), environment
    assert inherited_option(environment, "custom_firmware_target") == target
    base = diagnostic_profiles[environment.replace("_PRODUCTION", "")][0]
    assert config.get(environment, "extends") == base
    flags = config.get(environment, "build_flags")
    assert f"${{{base}.build_flags}}" in flags
    assert "-DCORE_DEBUG_LEVEL=0" in flags
    assert "-DFIRMWARE_DIAGNOSTICS=0" in flags
    assert "-DARDUINO_USB_CDC_ON_BOOT=0" in flags
    assert "-DDEBUG=0" not in flags
    assert "-DCORE_DEBUG_LEVEL=2" not in flags
    assert "-DFIRMWARE_DIAGNOSTICS=1" not in flags
    assert "-DARDUINO_USB_CDC_ON_BOOT=1" not in flags
    assert "-DRIDE_AUTOMATION_SHADOW=1" in flags
    assert "-DMAP_STABLE_CAMERA=1" in flags
    assert "-DRIDE_AUTOMATION_INTERNAL_CONTROL=1" in flags
    assert "-DDETAILED_RIDE_DIAGNOSTICS=0" in flags
    assert "-DRIDE_AUTOMATION_TRACE=1" not in flags
    assert "-DRIDE_AUTOMATION_AUTOMATIC_START=1" not in flags
    unflags = config.get(environment, "build_unflags")
    assert "${waveshare_amoled_common.build_unflags}" in unflags
    assert "-DDEBUG=1" not in unflags
    assert "-DDEVICE_REMOTE_DEBUG=1" not in flags
    assert "-DMAP_STREAM_DEVELOPMENT_TRUST=1" not in flags
    assert (
        inherited_option(environment, "board_build.partitions")
        == "partitions.csv"
    )

remote_debug_profiles = {
    "env:WAVESHARE_AMOLED_175_REMOTE_DEBUG": (
        "env:WAVESHARE_AMOLED_175",
        "WAVESHARE_AMOLED_175",
    ),
    "env:WAVESHARE_AMOLED_206_REMOTE_DEBUG": (
        "env:WAVESHARE_AMOLED_206",
        "WAVESHARE_AMOLED_206",
    ),
    "env:WAVESHARE_AMOLED_175_GNSS_REMOTE_DEBUG": (
        "env:WAVESHARE_AMOLED_175_GNSS",
        "WAVESHARE_AMOLED_175_GNSS",
    ),
}
for environment, (base, target) in remote_debug_profiles.items():
    assert config.get(environment, "extends") == base
    assert inherited_option(environment, "custom_firmware_target") == target
    flags = config.get(environment, "build_flags")
    assert f"${{{base}.build_flags}}" in flags
    assert "-DDEVICE_REMOTE_DEBUG=1" in flags
    assert "-DMAP_STREAM_DEVELOPMENT_TRUST=1" in flags

personal_profiles = {
    "env:WAVESHARE_AMOLED_175_PERSONAL": "env:WAVESHARE_AMOLED_175_PRODUCTION",
    "env:WAVESHARE_AMOLED_206_PERSONAL": "env:WAVESHARE_AMOLED_206_PRODUCTION",
}
for environment, production_profile in personal_profiles.items():
    assert config.get(environment, "extends") == production_profile
    assert inherited_option(environment, "custom_firmware_target") == inherited_option(
        production_profile, "custom_firmware_target"
    )
    flags = config.get(environment, "build_flags")
    assert f"${{{production_profile}.build_flags}}" in flags
    assert "-DMAP_STREAM_DEVELOPMENT_TRUST=1" in flags
    assert "-DDEVICE_REMOTE_DEBUG=1" not in flags
    assert inherited_option(environment, "board_build.partitions") == "partitions.csv"

# Map style comparison images are the production profile plus one compile-time
# override. Both production sizes and the GNSS variant use the AMOLED default.
for board, macro in (("175", "175"), ("175_GNSS", "175"), ("206", "206")):
    production = f"env:WAVESHARE_AMOLED_{board}_PRODUCTION"
    flags = inherited_option(production, "build_flags").split()
    assert f"-DWAVESHARE_AMOLED_{macro}" in flags
    assert "-DMAP_STABLE_CAMERA=1" in flags

map_style_flags = {
    "_MAP_CLASSIC": ["-DMAP_VISUAL_DETAIL=0"],
    "_MAP_ENHANCED": ["-DMAP_VISUAL_DETAIL=1"],
    "_MAP_ENHANCED_DAY": ["-DMAP_VISUAL_DETAIL=1", "-DMAP_VISUAL_DAY=1"],
    "_MAP_BALANCED": ["-DMAP_VISUAL_DETAIL=3"],
    "_MAP_BALANCED_DAY": ["-DMAP_VISUAL_DETAIL=3", "-DMAP_VISUAL_DAY=1"],
    "_MAP_FULL": ["-DMAP_VISUAL_DETAIL=2"],
    "_MAP_FULL_DAY": ["-DMAP_VISUAL_DETAIL=2", "-DMAP_VISUAL_DAY=1"],
}
map_style_profiles = {
    f"env:WAVESHARE_AMOLED_{board}{suffix}": (board, style)
    for board in ("175", "206")
    for suffix, style in map_style_flags.items()
}
for environment, (board, style) in map_style_profiles.items():
    production = f"env:WAVESHARE_AMOLED_{board}_PRODUCTION"
    assert config.get(environment, "extends") == production
    # Nothing but the style differs, so an A/B result is about the style.
    assert set(config.options(environment)) == {"extends", "build_flags"}
    assert inherited_option(environment, "build_flags").split() == [
        *inherited_option(production, "build_flags").split(), *style
    ]
    for privilege in (
        "-DDEVICE_REMOTE_DEBUG=1",
        "-DMAP_STREAM_DEVELOPMENT_TRUST=1",
        "-DMAP_STREAM_QUALIFICATION_TRUST=1",
        "-DMAP_NAVIGATION_DESIGN_REPLAY=1",
        "-DMAP_POIS_RUNTIME_ENABLED=1",
        "-DFIRMWARE_DIAGNOSTICS=1",
    ):
        assert privilege not in inherited_option(environment, "build_flags")
for environment in config.sections():
    if environment.startswith("env:"):
        assert (
            "-DMAP_VISUAL_" in inherited_option(environment, "build_flags")
        ) == (environment in map_style_profiles), environment

simulator_profile = "env:WAVESHARE_AMOLED_175_SIMULATOR"
assert config.get(simulator_profile, "extends") == "env:WAVESHARE_AMOLED_175"
assert inherited_option(simulator_profile, "custom_firmware_target") == "WAVESHARE_AMOLED_175"
simulator_flags = inherited_option(simulator_profile, "build_flags")
assert "-DMAP_STREAM_DEVELOPMENT_TRUST=1" in simulator_flags
assert "-DDEVICE_REMOTE_DEBUG=1" not in simulator_flags
for environment in config.sections():
    if environment.startswith("env:"):
        assert ("-DBICINO_SIMULATOR_MAP_LAN=1" in inherited_option(
            environment, "build_flags"
        )) == (environment == simulator_profile)
    if (
        not environment.startswith("env:")
        or environment in remote_debug_profiles
        or environment in personal_profiles
        or environment == simulator_profile
    ):
        continue
    assert "-DMAP_STREAM_DEVELOPMENT_TRUST=1" not in config.get(
        environment,
        "build_flags",
        fallback="",
    )

large_diagnostic_profiles = (
    *remote_debug_profiles,
    "env:WAVESHARE_AMOLED_175_MAPIO_DIAGNOSTICS",
    "env:WAVESHARE_AMOLED_206_MAPIO_DIAGNOSTICS",
    "env:WAVESHARE_AMOLED_175_POWER_METRICS",
    "env:WAVESHARE_AMOLED_206_POWER_METRICS",
    "env:WAVESHARE_AMOLED_175_LIGHT_SLEEP",
    "env:WAVESHARE_AMOLED_206_LIGHT_SLEEP",
)
for environment in large_diagnostic_profiles:
    assert (
        inherited_option(environment, "board_build.partitions")
        == "partitions_remote_debug.csv"
    )

# esp32/partition_layouts.json is the numeric source of truth. Each current
# CSV must render exactly its registered table, and only current layouts have
# CSVs: the legacy generation is kept for recovery and migration recipes.
layouts = partition_layouts.load()
production_layout = layouts.current("production")
development_layout = layouts.current("development")
assert production_layout.csv == "partitions.csv"
assert development_layout.csv == "partitions_remote_debug.csv"
assert sorted(path.name for path in project_dir.glob("*.csv")) == [
    "partitions.csv",
    "partitions_remote_debug.csv",
]
for layout in (production_layout, development_layout):
    rows = partition_layouts.parse_csv(project_dir / layout.csv)
    assert rows == layout.partitions, layout.csv
    assert partition_layouts.encode_table(rows) == layout.table_bytes()
# Profile switching within the current generation never relocates FFat, and the
# coredump keeps its retained panic evidence at the same place in every layout.
assert production_layout.ffat == development_layout.ffat
assert production_layout.ffat.offset == 0x810000
assert production_layout.ffat.size == 0x700000
assert [slot.size for slot in production_layout.application_slots] == [
    0x400000,
    0x400000,
]
assert [slot.size for slot in development_layout.application_slots] == [0x800000]
for layout in layouts.layouts:
    assert layout.partition("coredump").record() == (
        "coredump", 0x01, 0x03, 0xF10000, 0xF0000
    )
production_behaviour = (
    "_PRODUCTION",
    "_LIFECYCLE_QUALIFICATION",
    "_PERSONAL",
    "_USB_RECOVERY_VALIDATION",
    *map_style_flags,
)
waveshare_profiles = [
    section
    for section in config.sections()
    if re.match(r"env:WAVESHARE_(AMOLED|EPAPER)_", section)
]
assert waveshare_profiles
for section in waveshare_profiles:
    layout = layouts.for_csv(inherited_option(section, "board_build.partitions"))
    assert layout.status == "current", section
    if section.endswith(production_behaviour):
        assert layout is production_layout, section

light_sleep_profiles = {
    "env:WAVESHARE_AMOLED_175_LIGHT_SLEEP": (
        "env:WAVESHARE_AMOLED_175_POWER_METRICS",
        "WAVESHARE_AMOLED_175",
    ),
    "env:WAVESHARE_AMOLED_206_LIGHT_SLEEP": (
        "env:WAVESHARE_AMOLED_206_POWER_METRICS",
        "WAVESHARE_AMOLED_206",
    ),
}
for environment, (base, target) in light_sleep_profiles.items():
    assert config.get(environment, "extends") == base
    assert inherited_option(environment, "custom_firmware_target") == target
    sdkconfig = config.get(environment, "custom_sdkconfig")
    assert "CONFIG_PM_ENABLE=y" in sdkconfig
    assert "CONFIG_FREERTOS_USE_TICKLESS_IDLE=y" in sdkconfig
    assert "CONFIG_FREERTOS_USE_TICKLESS_IDLE=n" not in sdkconfig
    assert "CONFIG_PM_LIGHT_SLEEP_CALLBACKS=y" in sdkconfig
    for watchdog_setting in (
        "CONFIG_ESP_TASK_WDT_INIT=y",
        "CONFIG_ESP_TASK_WDT_PANIC=y",
        "CONFIG_ESP_TASK_WDT_TIMEOUT_S=5",
        "CONFIG_ESP_TASK_WDT_CHECK_IDLE_TASK_CPU0=y",
        "CONFIG_ESP_TASK_WDT_CHECK_IDLE_TASK_CPU1=n",
    ):
        assert watchdog_setting in inherited_option(environment, "custom_sdkconfig")
    assert "CONFIG_ARDUINO_LOOP_STACK_SIZE=16384" in sdkconfig
    assert "CONFIG_BT_NIMBLE_HOST_TASK_STACK_SIZE=8192" in sdkconfig
    assert "CONFIG_SPIRAM_MALLOC_RESERVE_INTERNAL=98304" in sdkconfig
    assert "CONFIG_SPIRAM_MALLOC_ALWAYSINTERNAL" not in sdkconfig
    assert "CONFIG_MBEDTLS_INTERNAL_MEM_ALLOC=n" in sdkconfig
    assert "CONFIG_MBEDTLS_EXTERNAL_MEM_ALLOC=n" in sdkconfig
    assert "CONFIG_MBEDTLS_DEFAULT_MEM_ALLOC=y" in sdkconfig
    assert "CONFIG_MBEDTLS_CUSTOM_MEM_ALLOC=n" in sdkconfig
    assert "CONFIG_MBEDTLS_ASYMMETRIC_CONTENT_LEN=y" in sdkconfig
    assert "CONFIG_MBEDTLS_SSL_IN_CONTENT_LEN=16384" in sdkconfig
    assert "CONFIG_MBEDTLS_SSL_OUT_CONTENT_LEN=4096" in sdkconfig
    assert "CONFIG_MBEDTLS_SSL_PROTO_DTLS=n" in sdkconfig
    assert "CONFIG_MBEDTLS_DYNAMIC_BUFFER=y" in sdkconfig
    assert "CONFIG_MBEDTLS_DYNAMIC_FREE_CONFIG_DATA" not in sdkconfig
    assert "CONFIG_MBEDTLS_DYNAMIC_FREE_CA_CERT" not in sdkconfig
    assert "CONFIG_MBEDTLS_SSL_MAX_CONTENT_LEN" not in sdkconfig
    assert "CONFIG_LWIP_PPP_SUPPORT=n" in sdkconfig
    assert "CONFIG_LWIP_IP_FORWARD=n" in sdkconfig
    assert "CONFIG_LWIP_IPV6=n" in sdkconfig
    assert "CONFIG_LWIP_IPV4_NAPT=n" in sdkconfig
    flags = config.get(environment, "build_flags")
    assert f"${{{base}.build_flags}}" in flags
    assert "-DAUTOMATIC_LIGHT_SLEEP_EXPERIMENT=1" in flags

assert "CONFIG_GPIO_CTRL_FUNC_IN_IRAM=y" not in config.get(
    "env:WAVESHARE_AMOLED_175_LIGHT_SLEEP", "custom_sdkconfig"
)
assert "CONFIG_GPIO_CTRL_FUNC_IN_IRAM=y" in config.get(
    "env:WAVESHARE_AMOLED_206_LIGHT_SLEEP", "custom_sdkconfig"
)

# Every board-named firmware profile reports the stable hardware/OTA target;
# BUILD_PROFILE remains the distinct PIO environment identity in boot logs.
for section in config.sections():
    profile = section.removeprefix("env:")
    if profile.startswith("WAVESHARE_AMOLED_175_GNSS"):
        # The variant is its own image and OTA identity.
        assert (
            inherited_option(section, "custom_firmware_target")
            == "WAVESHARE_AMOLED_175_GNSS"
        )
    elif profile.startswith("WAVESHARE_AMOLED_175"):
        assert (
            inherited_option(section, "custom_firmware_target")
            == "WAVESHARE_AMOLED_175"
        )
    elif profile.startswith("WAVESHARE_AMOLED_206"):
        assert (
            inherited_option(section, "custom_firmware_target")
            == "WAVESHARE_AMOLED_206"
        )

ci_workflow = (repo_root / ".github/workflows/ci.yml").read_text()
firmware_routing = (
    repo_root / ".github/scripts/changed_components.py"
).read_text()
diagnostic_workflow = (
    repo_root / ".github/workflows/firmware-diagnostics.yml"
).read_text()
speaker_workflow = (
    repo_root / ".github/workflows/speaker-firmware.yml"
).read_text()
runtime_refresh_workflow = (
    repo_root / ".github/workflows/firmware-runtime-refresh.yml"
).read_text()
assert "env -u LD_LIBRARY_PATH python3 tools/build_firmware.py" in ci_workflow
assert "env -u LD_LIBRARY_PATH python3 tools/build_firmware.py" in diagnostic_workflow
assert "workflow_dispatch:" in diagnostic_workflow
assert "workflow_call:" in diagnostic_workflow
assert "schedule:" in diagnostic_workflow
assert "pull_request:" not in diagnostic_workflow
assert '      - "v*"' not in diagnostic_workflow
assert "branches:" not in diagnostic_workflow
assert "workflow_dispatch:" in speaker_workflow
assert "push:" not in speaker_workflow
assert "pull_request:" not in speaker_workflow
assert "env -u LD_LIBRARY_PATH python3 tools/build_firmware.py" in speaker_workflow
assert '.pio/open-bike-build/builds/$environment/current.json' in runtime_refresh_workflow
assert ".pio/open-bike-build/sdkconfig-defaults.json" not in runtime_refresh_workflow
for environment in light_sleep_profiles:
    profile = environment.removeprefix("env:")
    assert profile not in ci_workflow
    assert profile in diagnostic_workflow
for environment in remote_debug_profiles:
    profile = environment.removeprefix("env:")
    assert profile in firmware_routing
    assert profile in diagnostic_workflow

battery_validation = (
    repo_root / "docs/firmware-battery-life-hardware-validation.md"
).read_text()
assert "pio run -e WAVESHARE_AMOLED" not in battery_validation
assert "PLATFORMIO_BUILD_FLAGS=" not in battery_validation
assert "tools/build_firmware.py" in battery_validation

display_probe_profile = "env:WAVESHARE_AMOLED_206_DISPLAY_TEST"
assert config.get(display_probe_profile, "extends") == "env:WAVESHARE_AMOLED_206"
display_probe_flags = config.get(display_probe_profile, "build_flags")
assert "-DWAVESHARE_DISPLAY_PROBE=1" in display_probe_flags
display_probe = display_probe_profile.removeprefix("env:")
# The probe may be named by its artifact assertion, never hard-coded into
# the general CI build matrix. The path selector still chooses the profile.
assert ci_workflow.count(display_probe) == 1
assert f"            {display_probe})" in ci_workflow
assert display_probe in diagnostic_workflow

speaker_source = (project_dir / "speaker_honk_test.cpp").read_text()
speaker_implementation = (project_dir / "lib/speaker/speaker.cpp").read_text()
codec_data_i2s = (
    project_dir
    / "lib/esp_codec_dev/src/platform/audio_codec_data_i2s.c"
).read_text()
assert "SPEAKER_CYCLE schema=1" in speaker_source
assert "100 tracked playback cycles complete" in speaker_source
assert "gpio_get_level(GPIO_NUM_46)" in speaker_source
assert "heap_caps_get_free_size(MALLOC_CAP_DEFAULT)" in speaker_source
assert "heap_caps_get_minimum_free_size(MALLOC_CAP_DEFAULT)" in speaker_source
for board in ("175", "206"):
    profile = f"env:WAVESHARE_AMOLED_{board}_SPEAKER_HONK"
    assert config.get(profile, "extends") == f"env:WAVESHARE_AMOLED_{board}"
    assert "+<../speaker_honk_test.cpp>" in config.get(profile, "build_src_filter")
    assert profile.removeprefix("env:") not in ci_workflow
    assert profile.removeprefix("env:") in speaker_workflow
assert speaker_source.index("boot_diagnostics::begin()") < speaker_source.index(
    "waveshare_board::i2c::configureBus()"
)
assert speaker_source.index(
    "waveshare_board::i2c::configureBus()"
) < speaker_source.index("waveshare_board::initializePowerManagement()")
assert "boot_diagnostics::safeModeActive()" in speaker_source
assert "boot_diagnostics::markReady()" in speaker_source
assert "waveshare_board::speaker::requestPlayTracked" in speaker_source
assert "waveshare_board::speaker::latestPlaybackCompletion" in speaker_source
assert "TrackedPlaybackResult::Succeeded" in speaker_source
assert "TrackedPlaybackResult::Failed" in speaker_source
assert "playbackSucceeded = playNow(sound)" in speaker_implementation
cleanup_call = speaker_implementation.index(
    "cleanupSucceeded = releaseCodecResources();"
)
completion_publish = speaker_implementation.index(
    "recordPlaybackCompletion(\n        request.requestId"
)
assert cleanup_call < completion_publish
assert "retrying retained cleanup state once" in speaker_implementation
assert "codecInterface->close" not in speaker_implementation
assert "dataInterface->close" not in speaker_implementation
assert "i2s_channel_enable(txChannel)" not in speaker_implementation
assert "_i2s_disable_for_reconfiguration" in codec_data_i2s
assert "if (*enabled == false)" in codec_data_i2s
assert codec_data_i2s.index("if (*enabled == false)") < codec_data_i2s.index(
    "_i2s_drv_enable(i2s_data, playback, false)"
)
format_setup = codec_data_i2s[
    codec_data_i2s.index("static int _i2s_data_set_fmt("):
    codec_data_i2s.index("static int _i2s_data_read(")
]
assert "_i2s_disable_for_reconfiguration(i2s_data, true)" in format_setup
assert "_i2s_disable_for_reconfiguration(i2s_data, false)" in format_setup
assert "_i2s_drv_enable(i2s_data, true, false);" not in format_setup
assert "_i2s_drv_enable(i2s_data, false, false);" not in format_setup
codec_open = speaker_implementation.index("esp_codec_dev_open(speakerDevice")
channel_enabled = speaker_implementation.index(
    "resourceState.channelEnabled = true;", codec_open
)
assert codec_open < channel_enabled
failed_init = speaker_implementation[
    speaker_implementation.index("bool failInitialization("):
    speaker_implementation.index("bool initializeCodec()")
]
assert "releaseCodecResources()" not in failed_init
assert "!codecReady || uxQueueMessagesWaiting(soundQueue) == 0" in (
    speaker_implementation
)
assert "cleanupSucceeded = releaseCodecResources();" in speaker_implementation
assert "(void)releaseCodecResources();" in speaker_implementation
assert "playbackRequestLifecycleSucceeded(" in speaker_implementation[
    completion_publish:
]
startup_ready_guard = speaker_source.index("if (startupSoundsCompleted ==")
assert startup_ready_guard < speaker_source.index("boot_diagnostics::markReady()")
assert startup_ready_guard < speaker_source.index(
    "boot_diagnostics::completeStage(boot_diagnostics::Stage::Speaker)"
)
assert "startupSoundsCompleted" in speaker_source
assert "if (!testInitialized)" in speaker_source

boot_policy_source = (
    project_dir / "lib/boot_diagnostics/boot_diagnostics_policy.hpp"
).read_text()
assert "kStructuredSerialTxBufferSize = 4096" in boot_policy_source
main_source = (project_dir / "src/main.cpp").read_text()
for source in (main_source, speaker_source):
    assert "Serial.setTxBufferSize(" in source
    assert "boot_diagnostics::kStructuredSerialTxBufferSize" in source

# Keep every raw I2C write transaction behind i2c_bus.cpp, where the AXP2101
# allowlist is enforced. Direct requestFrom() reads remain permitted.
i2c_boundary = (project_dir / "lib/waveshare_board/i2c_bus.cpp").resolve()
raw_write_pattern = re.compile(r"\bWire\s*\.\s*beginTransmission\s*\(")
raw_write_offenders: list[str] = []
source_paths = set(project_dir.glob("*.cpp")) | set(project_dir.glob("*.ino"))
for source_root in (project_dir / "src", project_dir / "lib"):
    for suffix in ("*.cpp", "*.hpp", "*.h", "*.ino"):
        source_paths.update(source_root.rglob(suffix))
for source_path in sorted(source_paths):
    if source_path.resolve() == i2c_boundary:
        continue
    if raw_write_pattern.search(source_path.read_text(errors="ignore")):
        raw_write_offenders.append(str(source_path.relative_to(project_dir)))
assert not raw_write_offenders, (
    "raw Wire.beginTransmission() bypasses the AXP2101 policy boundary: "
    + ", ".join(raw_write_offenders)
)

release_candidate_workflow = (
    repo_root / ".github/workflows/firmware-release-candidate.yml"
).read_text()
# Production is built once in the required CI workflow. The candidate consumes
# its checked bytes only after that workflow has completed successfully.
canonical_ci = (repo_root / ".github/workflows/ci.yml").read_text()
assert "env -u LD_LIBRARY_PATH python3 tools/build_firmware.py" in canonical_ci
assert "name: verified-production-${{ matrix.target }}" in canonical_ci
assert "needs: validate" in release_candidate_workflow
assert "name: verified-production-${{ matrix.environment }}" in release_candidate_workflow
assert "firmware_release_candidate.py record" in release_candidate_workflow
for environment in remote_debug_profiles:
    assert environment.removeprefix("env:") not in release_candidate_workflow
for environment in personal_profiles:
    profile = environment.removeprefix("env:")
    assert profile not in release_candidate_workflow
    assert profile not in firmware_routing
for environment in map_style_profiles:
    profile = environment.removeprefix("env:")
    assert profile not in release_candidate_workflow
    assert profile not in firmware_routing
for environment, target in expected_targets.items():
    profile = environment.removeprefix("env:")
    mapping = f"target: {target}\n            environment: {profile}"
    assert mapping in release_candidate_workflow

isolated_poi = "env:WAVESHARE_AMOLED_175_POI_ISOLATED_LIFECYCLE_QUALIFICATION"
assert isolated_poi.endswith("_LIFECYCLE_QUALIFICATION")  # Retain reserve gate.
assert config.get(isolated_poi, "extends") == (
    "env:WAVESHARE_AMOLED_175_POI_LIFECYCLE_QUALIFICATION"
)
assert inherited_option(isolated_poi, "board_build.partitions") == "partitions.csv"
assert "-DMAP_POIS_RUNTIME_ENABLED=1" in inherited_option(isolated_poi, "build_flags")
for section in config.sections():
    if section.startswith("env:"):
        flags = inherited_option(section, "build_flags")
        assert ("-DMAP_STREAM_QUALIFICATION_TRUST=1" in flags) == (section == isolated_poi), section
assert isolated_poi.removeprefix("env:") not in release_candidate_workflow
assert isolated_poi.removeprefix("env:") not in firmware_routing

# Standard 1.75 dev and production carry PWR wake, including their derivatives.
# Other board families require their own explicit rollout.
wake_flag = "-DPWR_KEY_DEEP_SLEEP_WAKE=1"
wake_targets = {"WAVESHARE_AMOLED_175"}
control = "env:WAVESHARE_AMOLED_175_BOOT_ONLY"
assert config.get(control, "extends") == "env:WAVESHARE_AMOLED_175"
assert inherited_option(control, "build_flags") == inherited_option("env:WAVESHARE_AMOLED_175", "build_flags")
assert inherited_option(control, "build_unflags").split() == [
    *inherited_option("env:WAVESHARE_AMOLED_175", "build_unflags").split(), wake_flag
]
assert control.removeprefix("env:") not in release_candidate_workflow
for board in ("175", "175_GNSS", "206"):
    base = f"env:WAVESHARE_AMOLED_{board}"
    bench = base + "_PWR_WAKE_TEST"
    assert config.get(bench, "extends") == base
    assert bench.removeprefix("env:") not in release_candidate_workflow
    assert not extends_production(bench)
    for profile in (base, base + "_PRODUCTION", bench):
        flags = inherited_option(profile, "build_flags").split()
        assert (wake_flag in flags) == (base.removeprefix("env:") in wake_targets or profile == bench), profile

for section in config.sections():
    if not section.startswith("env:"):
        continue
    if section == "env:WAVESHARE_TEST":  # Standalone display sketch.
        assert "PWR_KEY_DEEP_SLEEP_WAKE" not in inherited_option(section, "build_flags")
        continue
    target = inherited_option(section, "custom_firmware_target")
    expected = section != control and (
        target in wake_targets or section.endswith("_PWR_WAKE_TEST")
    )
    flags = inherited_option(section, "build_flags").split()
    unflags = inherited_option(section, "build_unflags").split()
    defines = [flag for flag in flags if "PWR_KEY_DEEP_SLEEP_WAKE" in flag and flag not in unflags]
    assert defines == ([wake_flag] if expected else []), (section, defines)
# The firmware treats an undefined flag as off.
assert "#ifndef PWR_KEY_DEEP_SLEEP_WAKE\n#define PWR_KEY_DEEP_SLEEP_WAKE 0\n" in (
    project_dir / "lib/power/pwr_key_wake_policy.hpp").read_text()

print("firmware production profile contracts passed")
