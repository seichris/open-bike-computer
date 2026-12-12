#!/usr/bin/env python3

import hashlib
import configparser
import io
import json
import os
import py_compile
import struct
import subprocess
import sys
import tarfile
import tempfile
import types
import unittest
import zipfile
from contextlib import redirect_stderr, redirect_stdout
from io import StringIO
from pathlib import Path
from unittest.mock import patch

from build_firmware import (
    _require_no_exception_library_objects,
    _require_stack_protector_scope,
    BuildError,
    WAVESHARE_PLATFORM_URL,
    _bootstrap_build_cache_identity,
    _resolved_device_port,
    _custom_core_project_text,
    _consume_link_timing,
    _record_build_phase_timings,
    _deterministic_build_environment,
    _require_dynamic_tls_link,
    _verified_platformio_project_config,
    _seed_pinned_scons_package,
    _print_provenance,
    build_firmware,
    main,
    upload_firmware,
)
from firmware_build_identity import (
    build_timestamp_from_source_date_epoch,
    firmware_git_identity,
)
from generated_sdkconfig import (
    FLASH_PLAN_APP_OFFSET_PLACEHOLDER,
    FLASH_PLAN_FILENAME,
    FLASH_PLAN_PORT_PLACEHOLDER,
    FLASH_PLAN_SCHEMA,
    GeneratedSdkconfigError,
    PRODUCTION_APPLICATION_RESERVE_BYTES,
    PRODUCTION_LAYOUT_SUFFIXES,
    SIMULATOR_ENVIRONMENT,
    _execution_tree_sha256,
    WAVESHARE_PLATFORM_ARCHIVE_SHA256,
    WAVESHARE_PLATFORM_PACKAGES,
    WAVESHARE_PLATFORM_PACKAGES_SHA256,
    record_generated_sdkconfig_defaults,
    recognized_generated_sdkconfigs,
)
from record_flash_plan import record_flash_plan
from firmware_compile_cache import STACK_PROTECTED_LIBRARIES
if __package__:
    from .elf_fixtures import write_elf_object
else:
    from elf_fixtures import write_elf_object
import partition_layouts
from pioarduino_custom_core import (
    IDF_EXACT_REQUIREMENTS,
    UPSTREAM_AMBIENT_UV_FALLBACK,
    UPSTREAM_COMPONENT_ARCHIVE_COPY,
    UPSTREAM_LINKER_EXPORT,
    UPSTREAM_EDITABLE_ESPTOOL,
    UPSTREAM_ESPTOOL_MATCH,
    UPSTREAM_EXTERNAL_UV_INSTALL,
    UPSTREAM_GENERATED_PROJECT_CLEANUP,
    UPSTREAM_IDF_INSTALL_COMMAND,
    UPSTREAM_INTERNET_INSTALL_GATE,
    UPSTREAM_NESTED_PIO_BLOCK,
    UPSTREAM_PENV_INSTALL_GUARD,
    UPSTREAM_PENV_URLLIB3_REQUIREMENT,
    UPSTREAM_PLATFORMIO_REQUIREMENT,
    UPSTREAM_ROOT_INSTALL_COMMAND,
)

PARTITION_LAYOUTS = partition_layouts.load()
PRODUCTION_SLOT_BYTES = (
    PARTITION_LAYOUTS.current("production").application_slots[0].size
)


DUMMY_FILES = {
    "CMakeLists.txt": (
        'idf_component_register(SRCS "sketch.cpp" "arduino-lib-builder-gcc.c" '
        '"arduino-lib-builder-cpp.cpp" "arduino-lib-builder-as.S" '
        'INCLUDE_DIRS ".")\n'
    ),
    "idf_component.yml": "dependencies:\n  idf: \">=5.1\"\n",
    "sketch.cpp": "#include \"Arduino.h\"\nvoid setup() {}\nvoid loop() {}\n",
    "arduino-lib-builder-gcc.c": "",
    "arduino-lib-builder-cpp.cpp": "",
    "arduino-lib-builder-as.S": "",
}

PIOARDUINO_ROOT_CMAKE = """cmake_minimum_required(VERSION 3.16.0)
include($ENV{IDF_PATH}/tools/cmake/project.cmake)
project(esp32)
"""
PIOARDUINO_DEPENDENCIES_LOCK = """dependencies:
  idf:
    version: '>=5.0'
direct_dependencies:
- idf
manifest_hash: 0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
target: esp32s3
version: 2.0.0
"""

GENERATED_CONFIG = """# Automatically generated file. DO NOT EDIT.
# Espressif IoT Development Framework (ESP-IDF) Project Configuration
#
CONFIG_PM_ENABLE=y
"""

RUNTIME_PROVENANCE = json.dumps(
    {
        "lockSetId": "unit-test-lock",
        "manifestSha256": "1" * 64,
        "target": "macos-arm64-cp313",
        "bundleSha256": "2" * 64,
        "pythonVersion": "3.13.15",
        "pythonExecutableSha256": "3" * 64,
        "runtimeTreeSha256": "4" * 64,
        "pioSha256": "5" * 64,
        "uvSha256": "6" * 64,
        "platformioVersion": "6.1.18",
        "topLevelDistributionSha256": "7" * 64,
        "pioarduinoRootDistributionSha256": "8" * 64,
        "espIdfDistributionSha256": "9" * 64,
        "uvDistributionSha256": "a" * 64,
        "esptoolDistributionSha256": "b" * 64,
        "platformArchiveSha256": WAVESHARE_PLATFORM_ARCHIVE_SHA256,
        "platformPackagesSha256": WAVESHARE_PLATFORM_PACKAGES_SHA256,
    },
    sort_keys=True,
)


class DynamicTlsLinkProofTests(unittest.TestCase):
    environment = "WAVESHARE_AMOLED_175_REMOTE_DEBUG"

    def setUp(self):
        self.temp_dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp_dir.cleanup)
        self.project_dir = Path(self.temp_dir.name)
        cache_patch = patch.dict(os.environ, {"OPEN_BIKE_FIRMWARE_BUILD_CACHE": str(self.project_dir.resolve() / ".pio/shared-cache")})
        cache_patch.start()
        self.addCleanup(cache_patch.stop)

    def write_sdkconfig(self, dynamic: bool) -> None:
        value = "CONFIG_MBEDTLS_DYNAMIC_BUFFER=y\n" if dynamic else ""
        (self.project_dir / f"sdkconfig.{self.environment}").write_text(
            value, encoding="utf-8"
        )

    def write_map(self, contents: str) -> None:
        path = (
            self.project_dir
            / ".pio"
            / "build"
            / self.environment
            / "firmware.map"
        )
        path.parent.mkdir(parents=True)
        path.write_text(contents, encoding="utf-8")

    def test_accepts_complete_dynamic_link_evidence(self):
        self.write_sdkconfig(dynamic=True)
        self.write_map(
            "\n".join(
                (
                    "esp_mbedtls_dynamic_impl.c.o",
                    "esp_ssl_srv.c.o __wrap_mbedtls_ssl_handshake_server_step",
                    "esp_ssl_tls.c.o __wrap_mbedtls_ssl_setup",
                )
            )
        )

        _require_dynamic_tls_link(self.project_dir, self.environment)

    def test_rejects_header_binary_mismatch(self):
        self.write_sdkconfig(dynamic=True)
        self.write_map("mbedtls_ssl_setup\n")

        with self.assertRaisesRegex(BuildError, "did not reach the linked firmware"):
            _require_dynamic_tls_link(self.project_dir, self.environment)

    def test_skips_link_proof_when_dynamic_buffers_are_disabled(self):
        self.write_sdkconfig(dynamic=False)

        _require_dynamic_tls_link(self.project_dir, self.environment)


def platform_archive_bytes() -> bytes:
    output = io.BytesIO()
    penv_source = "\n".join(
        (
            UPSTREAM_PLATFORMIO_REQUIREMENT,
            UPSTREAM_PENV_URLLIB3_REQUIREMENT,
            UPSTREAM_EXTERNAL_UV_INSTALL,
            UPSTREAM_PENV_INSTALL_GUARD,
            UPSTREAM_ROOT_INSTALL_COMMAND,
            UPSTREAM_INTERNET_INSTALL_GATE,
            UPSTREAM_AMBIENT_UV_FALLBACK,
            UPSTREAM_AMBIENT_UV_FALLBACK,
            UPSTREAM_ESPTOOL_MATCH,
            UPSTREAM_ESPTOOL_MATCH,
            UPSTREAM_EDITABLE_ESPTOOL,
            UPSTREAM_EDITABLE_ESPTOOL,
        )
    )
    with zipfile.ZipFile(output, "w") as archive:
        archive.writestr(
            "platform-espressif32-test/builder/frameworks/espidf.py",
            "\n".join(
                (
                    "before",
                    UPSTREAM_NESTED_PIO_BLOCK,
                    UPSTREAM_COMPONENT_ARCHIVE_COPY,
                    UPSTREAM_LINKER_EXPORT,
                    UPSTREAM_GENERATED_PROJECT_CLEANUP,
                    *(stale for stale, _ in IDF_EXACT_REQUIREMENTS),
                    UPSTREAM_IDF_INSTALL_COMMAND,
                    "after",
                )
            )
            + "\n",
        )
        archive.writestr(
            "platform-espressif32-test/builder/penv_setup.py",
            penv_source,
        )
        archive.writestr(
            "platform-espressif32-test/platform.json",
            '{"name":"espressif32"}\n',
        )
    return output.getvalue()


def runtime_provenance_for_platform(platform_sha256: str) -> str:
    value = json.loads(RUNTIME_PROVENANCE)
    value["platformArchiveSha256"] = platform_sha256
    return json.dumps(value, sort_keys=True)


class FirmwareBuildTests(unittest.TestCase):
    environment = "WAVESHARE_AMOLED_175"
    other_environment = "WAVESHARE_AMOLED_206"

    def setUp(self):
        self.temp_dir = tempfile.TemporaryDirectory()
        self.project_dir = Path(self.temp_dir.name)
        cache_patch = patch.dict(os.environ, {"OPEN_BIKE_FIRMWARE_BUILD_CACHE": str(self.project_dir.resolve() / ".pio/shared-cache")})
        cache_patch.start()
        self.addCleanup(cache_patch.stop)
        self.runtime_patch = patch.dict(
            os.environ,
            {
                "OPEN_BIKE_FIRMWARE_RUNTIME_PROVENANCE": RUNTIME_PROVENANCE,
                "OPEN_BIKE_FIRMWARE_PIOARDUINO_REQUIREMENTS": "/verified/pioarduino-root.txt",
                "OPEN_BIKE_FIRMWARE_ESP_IDF_REQUIREMENTS": "/verified/esp-idf.txt",
            },
        )
        self.runtime_patch.start()
        self.addCleanup(self.runtime_patch.stop)
        (self.project_dir / "platformio.ini").write_text(
            f"[env:{self.environment}]\nplatform = test\n"
            f"[env:{self.other_environment}]\nplatform = test\n",
            encoding="utf-8",
        )
        for relative in (
            "prebuild.py",
            "tools/build_firmware.py",
            "tools/generated_sdkconfig.py",
            "tools/pioarduino_custom_core.py",
            "tools/firmware_runtime.py",
            "tools/firmware_compile_cache.py",
            "tools/shared_firmware_cache.py",
        ):
            path = self.project_dir / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(f"unit test {relative}\n", encoding="utf-8")
        self.platform_archive = self.project_dir / ".pio/test-platform.zip"
        self.platform_archive.parent.mkdir()
        self.platform_archive.write_bytes(b"unit-test verified platform")
        self.platform_config_patch = patch(
            "build_firmware._verified_platformio_project_config",
            return_value=(
                self.project_dir / "platformio.ini",
                self.platform_archive,
            ),
        )
        self.platform_config_patch.start()
        self.addCleanup(self.platform_config_patch.stop)
        self.scons_seed_patch = patch(
            "build_firmware._seed_pinned_scons_package"
        )
        self.scons_seed_patch.start()
        self.addCleanup(self.scons_seed_patch.stop)
        self.initialize_git_repo()

    def tearDown(self):
        self.temp_dir.cleanup()

    def test_consumes_only_exact_link_timing_evidence(self):
        timing = (
            self.project_dir
            / ".pio/open-bike-build/phase-timings"
            / f"{self.environment}-link.json"
        )
        timing.parent.mkdir(parents=True)
        timing.write_text(
            json.dumps(
                {"schema": 1, "environment": self.environment, "linkMs": 17}
            )
            + "\n",
            encoding="utf-8",
        )
        self.assertEqual(
            _consume_link_timing(self.project_dir, self.environment), 17
        )
        self.assertFalse(timing.exists())
        timing.write_text(
            '{"schema":1,"environment":"wrong","linkMs":17}\n',
            encoding="utf-8",
        )
        with self.assertRaisesRegex(BuildError, "timing evidence is invalid"):
            _consume_link_timing(self.project_dir, self.environment)

    def write_dummy(self):
        dummy_dir = self.project_dir / ".dummy"
        dummy_dir.mkdir()
        for name, contents in DUMMY_FILES.items():
            (dummy_dir / name).write_text(contents, encoding="utf-8")
        (self.project_dir / "sdkconfig.defaults").write_text(
            GENERATED_CONFIG, encoding="utf-8"
        )

    def write_firmware(self, environment=None):
        environment = environment or self.environment
        firmware = (
            self.project_dir
            / ".pio"
            / "build"
            / environment
            / "firmware.elf"
        )
        firmware.parent.mkdir(parents=True, exist_ok=True)
        firmware.write_bytes(b"real firmware")
        firmware.with_suffix(".bin").write_bytes(b"real flash image")
        (firmware.parent / "bootloader.bin").write_bytes(b"real bootloader")
        # Every Waveshare build must leave Arduino_GFX objects without unwind
        # tables and keep the stack canary on each input-parsing library only.
        write_elf_object(
            firmware.parent / "lib306/GFX Library for Arduino/Arduino_GFX.cpp.o",
            (".text", ".literal"),
        )
        for library in sorted(STACK_PROTECTED_LIBRARIES):
            write_elf_object(
                firmware.parent / f"lib0a1/{library}/{library}.cpp.o",
                (".text", ".literal"),
                ("__stack_chk_fail", "__stack_chk_guard"),
            )
        (self.project_dir / f"sdkconfig.{environment}").write_text(
            GENERATED_CONFIG, encoding="utf-8"
        )
        self.write_partition_table(environment)
        self.write_flash_plan(environment)
        if os.environ.get("OPEN_BIKE_DETERMINISTIC_BUILD") == "1":
            defaults = self.project_dir / "sdkconfig.defaults"
            if not defaults.exists():
                defaults.write_text(GENERATED_CONFIG, encoding="utf-8")
            self.write_core_attestation(environment)

    def write_flash_plan(
        self,
        environment=None,
        *,
        ota_data_offset="0xe000",
        app_offset="0x10000",
        flash_mode="qio",
        extra_images=(),
    ):
        environment = environment or self.environment
        project_dir = self.project_dir.resolve()
        build_dir = project_dir / ".pio/build" / environment
        core = (
            project_dir
            / ".pio/open-bike-build/platformio"
            / environment
        )
        uploader = core / "penv/bin/esptool"
        images = [
            {"offset": "0x0", "path": str(build_dir / "bootloader.bin")},
            {"offset": "0x8000", "path": str(build_dir / "partitions.bin")},
            {
                "offset": ota_data_offset,
                "path": str(
                    core
                    / "packages/framework-arduinoespressif32/tools/partitions"
                    / "boot_app0.bin"
                ),
            },
        ]
        for offset, path, contents in extra_images:
            path = Path(path).resolve()
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(contents)
            images.append({"offset": offset, "path": str(path)})
        images.append(
            {
                "offset": FLASH_PLAN_APP_OFFSET_PLACEHOLDER,
                "path": str(build_dir / "firmware.bin"),
            }
        )
        command = [
            str(uploader),
            "--chip",
            "esp32s3",
            "--port",
            FLASH_PLAN_PORT_PLACEHOLDER,
            "--baud",
            "460800",
            "--before",
            "default-reset",
            "--after",
            "hard-reset",
            "write-flash",
            "-z",
            "--flash-mode",
            "keep",
            "--flash-freq",
            "keep",
            "--flash-size",
            "keep",
        ]
        command.extend(
            value
            for image in images
            for value in (image["offset"], image["path"])
        )
        plan = {
            "schema": FLASH_PLAN_SCHEMA,
            "environment": environment,
            "uploadPortPlaceholder": FLASH_PLAN_PORT_PLACEHOLDER,
            "uploader": str(uploader),
            "command": command,
            "platformioFlashParameters": {
                "mode": flash_mode,
                "frequency": "80m",
                "size": "detect",
            },
            "platformioAppOffset": app_offset,
            "images": images,
        }
        (build_dir / FLASH_PLAN_FILENAME).write_text(
            json.dumps(plan) + "\n", encoding="utf-8"
        )
        return plan

    def write_partition_table(
        self,
        environment=None,
        *,
        layout=None,
        ota_data_offset=None,
        app_offset=None,
        app_size=None,
    ):
        """Write the environment's registry table, or a deliberately odd one."""
        environment = environment or self.environment
        build_dir = self.project_dir / ".pio/build" / environment
        build_dir.mkdir(parents=True, exist_ok=True)
        if layout is None:
            layout = PARTITION_LAYOUTS.current(
                "production"
                if environment.endswith(PRODUCTION_LAYOUT_SUFFIXES)
                else "development"
            )
        partitions = []
        for partition in layout.partitions:
            if partition.name == "otadata" and ota_data_offset is not None:
                partition = partition_layouts.Partition(
                    partition.name,
                    partition.type,
                    partition.subtype,
                    ota_data_offset,
                    partition.size,
                )
            if partition.name == "app0" and (
                app_offset is not None or app_size is not None
            ):
                partition = partition_layouts.Partition(
                    partition.name,
                    partition.type,
                    partition.subtype,
                    partition.offset if app_offset is None else app_offset,
                    partition.size if app_size is None else app_size,
                )
            partitions.append(partition)
        (build_dir / "partitions.bin").write_bytes(
            partition_layouts.encode_table(partitions)
        )

    def write_core_attestation(self, environment=None):
        environment = environment or self.environment
        core = (
            self.project_dir
            / ".pio"
            / "open-bike-build"
            / "platformio"
            / environment
        )
        package_root = core / "packages"
        platform_root = core / "platforms/espressif32"
        files = (
            package_root / "framework-arduinoespressif32/package.json",
            package_root / "framework-arduinoespressif32-libs/package.json",
            package_root / "framework-arduinoespressif32-libs/esp32s3/sdkconfig",
            platform_root / "platform.json",
            platform_root / ".piopm",
            platform_root / "builder/frameworks/arduino.py",
            platform_root / "builder/frameworks/espidf.py",
            platform_root / "boards/esp32-s3-devkitc-1.json",
            package_root / (
                "framework-arduinoespressif32-libs/esp32s3/qio_opi/"
                "include/sdkconfig.h"
            ),
            package_root / (
                "framework-arduinoespressif32-libs/esp32s3/qio_opi/libcore.a"
            ),
            package_root / (
                "framework-arduinoespressif32-libs/esp32s3/lib/libgeneric.a"
            ),
            package_root / "framework-arduinoespressif32/cores/esp32/core.cpp",
            package_root / (
                "framework-arduinoespressif32/tools/partitions/boot_app0.bin"
            ),
        )
        for path in files:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(f"attested {path.name}\n", encoding="utf-8")
        for path in (
            core / "tools/toolchain-xtensa-esp-elf/bin/xtensa-esp-elf-gcc",
            core / "penv/bin/platformio-runtime.py",
            core / "penv/bin/esptool",
            core / "penv/.espidf-5.5.1/bin/python",
        ):
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(f"attested {path.name}\n", encoding="utf-8")
            path.chmod(0o755)
        (core / "lib").mkdir(exist_ok=True)
        (core / "globallib").mkdir(exist_ok=True)
        (core / "boards").mkdir(exist_ok=True)
        return core

    def write_bootstrapped_toolchain(self):
        package = (
            self.project_dir
            / ".pio"
            / "open-bike-build"
            / "platformio"
            / self.environment
            / "packages"
            / "toolchain-xtensa-esp-elf"
        )
        compiler = package / "bin" / "xtensa-esp-elf-gcc"
        compiler.parent.mkdir(parents=True, exist_ok=True)
        compiler.write_text("#!/bin/sh\n", encoding="utf-8")
        compiler.chmod(0o755)
        (package / "package.json").write_text("{}\n", encoding="utf-8")
        (package / ".piopm").write_text("{}\n", encoding="utf-8")

    def initialize_git_repo(self):
        if not (self.project_dir / ".git").is_dir():
            subprocess.run(
                ["git", "init", "-q"], cwd=self.project_dir, check=True
            )
            subprocess.run(
                ["git", "config", "user.email", "test@example.invalid"],
                cwd=self.project_dir,
                check=True,
            )
            subprocess.run(
                ["git", "config", "user.name", "Test"],
                cwd=self.project_dir,
                check=True,
            )
        (self.project_dir / ".gitignore").write_text(
            ".pio/\n.dummy/\nmanaged_components/\nsdkconfig.*\n",
            encoding="utf-8",
        )
        subprocess.run(
            [
                "git", "add", "platformio.ini", ".gitignore", "prebuild.py",
                "tools/build_firmware.py", "tools/generated_sdkconfig.py",
                "tools/pioarduino_custom_core.py", "tools/firmware_runtime.py",
                "tools/firmware_compile_cache.py", "tools/shared_firmware_cache.py",
            ],
            cwd=self.project_dir,
            check=True,
        )
        if subprocess.run(
            ["git", "diff", "--cached", "--quiet"], cwd=self.project_dir
        ).returncode != 0:
            subprocess.run(
                ["git", "commit", "-qm", "candidate"],
                cwd=self.project_dir,
                check=True,
            )
        return subprocess.check_output(
            ["git", "rev-parse", "HEAD"], cwd=self.project_dir, text=True
        ).strip()

    def test_records_resolved_arguments_without_shell_quote_leakage(self):
        class FakeEnvironment:
            def __init__(self, values):
                self.values = values

            def Clone(self):
                return FakeEnvironment(dict(self.values))

            def Replace(self, **values):
                self.values.update(values)

            def get(self, key, default=None):
                return self.values.get(key, default)

            def subst(self, expression):
                result = expression
                for key, value in self.values.items():
                    if isinstance(value, str):
                        result = result.replace(f"${{{key}}}", value)
                        result = result.replace(f"${key}", value)
                return result

        build_dir = self.project_dir / "build with spaces"
        uploader = self.project_dir / "core with spaces/penv/bin/esptool"
        environment = FakeEnvironment(
            {
                "PIOENV": self.environment,
                "BUILD_DIR": str(build_dir),
                "PROGNAME": "firmware",
                "UPLOADER": f'"{uploader}"',
                "UPLOAD_PORT": "/dev/ignored",
                "ESP32_APP_OFFSET": "",
                "FLASH_EXTRA_IMAGES": [
                    ("0x0", "$BUILD_DIR/bootloader.bin")
                ],
                "UPLOADERFLAGS": [
                    "--chip",
                    "esp32s3",
                    "--port",
                    '"$UPLOAD_PORT"',
                    "--baud",
                    "460800",
                    "--before",
                    "default-reset",
                    "--after",
                    "hard-reset",
                    "write-flash",
                    "-z",
                    "--flash-mode",
                    "qio",
                    "--flash-freq",
                    "80m",
                    "--flash-size",
                    "detect",
                    "0x0",
                    "$BUILD_DIR/bootloader.bin",
                ],
            }
        )

        record_flash_plan(environment)

        plan = json.loads(
            (build_dir / FLASH_PLAN_FILENAME).read_text(encoding="utf-8")
        )
        self.assertEqual(plan["command"][0], str(uploader.resolve()))
        self.assertIn(FLASH_PLAN_PORT_PLACEHOLDER, plan["command"])
        self.assertNotIn(
            f'"{FLASH_PLAN_PORT_PLACEHOLDER}"', plan["command"]
        )
        self.assertEqual(
            plan["platformioFlashParameters"],
            {"mode": "qio", "frequency": "80m", "size": "detect"},
        )
        self.assertEqual(plan["platformioAppOffset"], "")
        self.assertEqual(
            plan["images"][-1]["offset"],
            FLASH_PLAN_APP_OFFSET_PLACEHOLDER,
        )
        for option in ("--flash-mode", "--flash-freq", "--flash-size"):
            self.assertEqual(
                plan["command"][plan["command"].index(option) + 1], "keep"
            )
        self.assertEqual(
            plan["command"][-1], str((build_dir / "firmware.bin").resolve())
        )

    def test_rebuilds_after_successful_custom_core_dummy_bootstrap(self):
        return_codes = iter((0, 0))
        calls = []

        def runner(command, cwd):
            calls.append((tuple(command), cwd))
            if len(calls) == 1:
                self.write_dummy()
            else:
                self.write_firmware()
            return subprocess.CompletedProcess(command, next(return_codes))

        firmware = build_firmware(self.project_dir, self.environment, runner=runner)

        self.assertEqual(len(calls), 2)
        self.assertTrue(firmware.is_file())
        self.assertFalse((self.project_dir / ".dummy").exists())

    def test_bootstrap_compiler_cache_is_source_and_platform_scoped(self):
        first = _bootstrap_build_cache_identity(
            self.environment, "a" * 40
        )
        second = _bootstrap_build_cache_identity(
            self.environment, "b" * 40
        )
        self.assertNotEqual(first, second)
        self.assertIn(WAVESHARE_PLATFORM_ARCHIVE_SHA256, first)
        self.assertIn(WAVESHARE_PLATFORM_PACKAGES_SHA256, first)

    def test_accepts_real_target_when_custom_core_leaves_dummy(self):
        calls = []

        def runner(command, cwd):
            calls.append((tuple(command), cwd))
            self.write_dummy()
            self.write_firmware()
            firmware = (
                self.project_dir
                / ".pio/build"
                / self.environment
                / "firmware.elf"
            )
            git_sha = subprocess.check_output(
                ["git", "rev-parse", "HEAD"],
                cwd=self.project_dir,
                text=True,
            ).strip()
            with firmware.open("ab") as stream:
                stream.write(self.environment.encode("utf-8"))
                stream.write(git_sha.encode("ascii"))
            return subprocess.CompletedProcess(command, 0)

        firmware = build_firmware(
            self.project_dir, self.environment, runner=runner
        )

        self.assertEqual(len(calls), 1)
        self.assertTrue(firmware.is_file())
        self.assertFalse((self.project_dir / ".dummy").exists())

    def test_rebuilds_after_failed_speaker_profile_dummy_bootstrap(self):
        return_codes = iter((1, 0))
        calls = []

        def runner(command, cwd):
            calls.append((tuple(command), cwd))
            if len(calls) == 1:
                self.write_dummy()
            else:
                self.write_firmware()
            return subprocess.CompletedProcess(command, next(return_codes))

        build_firmware(self.project_dir, self.environment, runner=runner)

        self.assertEqual(len(calls), 2)

    def test_removes_generated_root_project_files_after_failed_pass(self):
        calls = []

        def runner(command, cwd):
            calls.append((tuple(command), cwd))
            (self.project_dir / "CMakeLists.txt").write_text(
                PIOARDUINO_ROOT_CMAKE, encoding="utf-8"
            )
            (self.project_dir / "dependencies.lock").write_text(
                PIOARDUINO_DEPENDENCIES_LOCK, encoding="utf-8"
            )
            if len(calls) == 1:
                self.write_bootstrapped_toolchain()
                return subprocess.CompletedProcess(command, 1)
            self.write_firmware()
            return subprocess.CompletedProcess(command, 0)

        build_firmware(self.project_dir, self.environment, runner=runner)

        self.assertEqual(len(calls), 2)
        self.assertFalse((self.project_dir / "CMakeLists.txt").exists())
        self.assertFalse((self.project_dir / "dependencies.lock").exists())

    def test_rejects_preexisting_root_project_artifact(self):
        (self.project_dir / "CMakeLists.txt").write_text(
            PIOARDUINO_ROOT_CMAKE, encoding="utf-8"
        )

        with self.assertRaisesRegex(BuildError, "pre-existing root project"):
            build_firmware(
                self.project_dir,
                self.environment,
                runner=lambda *_args, **_kwargs: None,
            )

    def test_rejects_unrecognized_root_project_artifact_from_runner(self):
        def runner(command, cwd):
            (self.project_dir / "dependencies.lock").write_text(
                "user-owned content\n", encoding="utf-8"
            )
            return subprocess.CompletedProcess(command, 2)

        with self.assertRaisesRegex(BuildError, "unrecognized root project"):
            build_firmware(self.project_dir, self.environment, runner=runner)

        self.assertEqual(
            (self.project_dir / "dependencies.lock").read_text(encoding="utf-8"),
            "user-owned content\n",
        )

    def test_rebuilds_after_fresh_pioarduino_toolchain_bootstrap(self):
        calls = []

        def runner(command, cwd):
            calls.append((tuple(command), cwd))
            if len(calls) == 1:
                self.write_bootstrapped_toolchain()
                return subprocess.CompletedProcess(command, 1)
            self.write_firmware()
            return subprocess.CompletedProcess(command, 0)

        build_firmware(self.project_dir, self.environment, runner=runner)

        self.assertEqual(len(calls), 2)
        self.assertTrue(
            calls[0][0][3].endswith("platformio-bootstrap.ini")
        )
        self.assertTrue(
            calls[1][0][3].endswith("platformio-custom-core.ini")
        )

    def test_toolchain_then_custom_core_then_diagnostic_application(self):
        calls = []

        def runner(command, cwd):
            calls.append((tuple(command), cwd))
            if len(calls) == 1:
                self.write_bootstrapped_toolchain()
                return subprocess.CompletedProcess(command, 1)
            if len(calls) == 2:
                self.write_dummy()
                return subprocess.CompletedProcess(command, 1)
            self.write_firmware()
            return subprocess.CompletedProcess(command, 0)

        build_firmware(self.project_dir, self.environment, runner=runner)

        self.assertEqual(len(calls), 3)
        self.assertTrue(calls[0][0][3].endswith("platformio-bootstrap.ini"))
        self.assertTrue(calls[1][0][3].endswith("platformio-custom-core.ini"))
        self.assertEqual(
            calls[2][0][3], str(self.project_dir / "platformio.ini")
        )

    def test_custom_core_config_excludes_only_external_diagnostic_source(self):
        source = """[env:WAVESHARE_AMOLED_175_SPEAKER_HONK]
extends = env:WAVESHARE_AMOLED_175
build_src_filter =
  -<*>
  +<../speaker_honk_test.cpp>

[env:WAVESHARE_AMOLED_175]
build_flags = -DTEST=1
"""

        corrected = _custom_core_project_text(source)

        self.assertIn("build_src_filter =\n  -<*>\n", corrected)
        self.assertNotIn("speaker_honk_test.cpp", corrected)
        self.assertIn("[env:WAVESHARE_AMOLED_175]\n", corrected)

    def test_custom_core_config_rejects_mixed_external_source_filter(self):
        source = """[env:WAVESHARE_AMOLED_175_DIAGNOSTIC]
build_src_filter =
  -<*>
  +<src/main.cpp>
  +<../diagnostic.cpp>
"""

        with self.assertRaisesRegex(BuildError, "unsupported external"):
            _custom_core_project_text(source)

    def test_rejects_failed_build_with_incomplete_toolchain_bootstrap(self):
        def runner(command, cwd):
            package = (
                self.project_dir
                / ".pio/open-bike-build/platformio"
                / self.environment
                / "packages/toolchain-xtensa-esp-elf"
            )
            package.mkdir(parents=True)
            (package / "package.json").write_text("{}\n", encoding="utf-8")
            return subprocess.CompletedProcess(command, 2)

        with self.assertRaisesRegex(BuildError, "status 2"):
            build_firmware(self.project_dir, self.environment, runner=runner)

    def test_propagates_a_real_build_failure_without_dummy_source(self):
        def runner(command, cwd):
            return subprocess.CompletedProcess(command, 2)

        with self.assertRaisesRegex(BuildError, "status 2"):
            build_firmware(self.project_dir, self.environment, runner=runner)

    def test_rejects_success_without_firmware_elf(self):
        def runner(command, cwd):
            return subprocess.CompletedProcess(command, 0)

        with self.assertRaisesRegex(BuildError, "without the expected"):
            build_firmware(self.project_dir, self.environment, runner=runner)

    def test_rejects_success_without_flash_binary(self):
        def runner(command, cwd):
            firmware = (
                self.project_dir
                / ".pio/build"
                / self.environment
                / "firmware.elf"
            )
            firmware.parent.mkdir(parents=True, exist_ok=True)
            firmware.write_bytes(b"elf without flash image")
            return subprocess.CompletedProcess(command, 0)

        with self.assertRaisesRegex(BuildError, "firmware.bin"):
            build_firmware(self.project_dir, self.environment, runner=runner)

    def test_clean_waveshare_build_requires_upload_eligible_attestation(self):
        def runner(command, cwd):
            self.write_firmware()
            return subprocess.CompletedProcess(command, 0)

        with patch(
            "build_firmware.record_generated_sdkconfig_defaults",
            return_value=None,
        ):
            with self.assertRaisesRegex(
                BuildError, "did not produce upload-eligible"
            ):
                build_firmware(
                    self.project_dir,
                    self.environment,
                    runner=runner,
                )

    def test_dirty_diagnostic_build_may_remain_upload_ineligible(self):
        with (self.project_dir / "platformio.ini").open(
            "a", encoding="utf-8"
        ) as stream:
            stream.write("; intentional local diagnostic change\n")

        def runner(command, cwd):
            self.write_firmware()
            return subprocess.CompletedProcess(command, 0)

        output = StringIO()
        with (
            patch(
                "build_firmware.record_generated_sdkconfig_defaults",
                return_value=None,
            ),
            redirect_stdout(output),
        ):
            firmware = build_firmware(
                self.project_dir,
                self.environment,
                runner=runner,
            )

        self.assertTrue(firmware.is_file())
        self.assertIn("uploadEligible=0", output.getvalue())

    def test_dirty_build_never_consults_the_transport_publisher(self):
        # record_generated_sdkconfig_defaults returns None for a source
        # identity that is not a full Git SHA, so neither the publisher nor
        # the manifest status recorder runs; the build stays upload-ineligible.
        with (self.project_dir / "platformio.ini").open(
            "a", encoding="utf-8"
        ) as stream:
            stream.write("; intentional local diagnostic change\n")

        def runner(command, cwd):
            self.write_firmware()
            return subprocess.CompletedProcess(command, 0)

        output = StringIO()
        with (
            patch(
                "build_firmware.record_generated_sdkconfig_defaults",
                return_value=None,
            ),
            patch(
                "build_firmware.publish_shared_core",
                side_effect=AssertionError("a dirty build must not publish"),
            ),
            redirect_stdout(output),
        ):
            firmware = build_firmware(
                self.project_dir,
                self.environment,
                runner=runner,
            )

        self.assertTrue(firmware.is_file())
        self.assertIn("uploadEligible=0", output.getvalue())
        self.assertNotIn("sharedCoreTransport", output.getvalue())

    def test_build_subprocesses_preserve_hydrated_bytecode(self):
        # Hydration gives source files new mtimes but retains attested .pyc
        # contents. Real recursive Python imports must not rewrite that tree.
        root = self.project_dir / ".pio/hydrated-python"
        root.mkdir()
        module = root / "cached_probe.py"
        module.write_text("VALUE = 7\n", encoding="utf-8")
        uncached = root / "uncached_probe.py"
        uncached.write_text("VALUE = 9\n", encoding="utf-8")
        bytecode = Path(py_compile.compile(str(module), doraise=True))
        original = bytecode.read_bytes()
        os.utime(module, (1, 1))
        before = _execution_tree_sha256(root)
        identity = subprocess.check_output(
            ["git", "rev-parse", "HEAD"], cwd=self.project_dir, text=True
        ).strip()
        probe = (
            "import sys; "
            f"sys.path.insert(0, {str(root)!r}); "
            "import cached_probe, uncached_probe; "
            "assert cached_probe.VALUE == 7 and uncached_probe.VALUE == 9"
        )
        recursive_probe = (
            "import subprocess, sys; assert sys.dont_write_bytecode; "
            f"subprocess.run([sys.executable, '-c', {probe!r}], check=True)"
        )
        with patch.dict(os.environ, {"PYTHONDONTWRITEBYTECODE": ""}):
            with _deterministic_build_environment(
                self.project_dir, self.environment, identity,
                self.platform_archive, self.project_dir / "platformio.ini"
            ):
                self.assertEqual(os.environ.get("PYTHONDONTWRITEBYTECODE"), "1")
                subprocess.run([sys.executable, "-c", recursive_probe], check=True)
            self.assertEqual(os.environ["PYTHONDONTWRITEBYTECODE"], "")
        self.assertEqual(bytecode.read_bytes(), original)
        self.assertEqual(_execution_tree_sha256(root), before)

        # Positive control: the stale timestamp really would rewrite bytecode
        # without the build policy, and a source-only import would add a file.
        unprotected_environment = dict(os.environ)
        unprotected_environment.pop("PYTHONDONTWRITEBYTECODE", None)
        subprocess.run([sys.executable, "-c", probe], env=unprotected_environment,
                       check=True)
        self.assertNotEqual(bytecode.read_bytes(), original)
        self.assertNotEqual(_execution_tree_sha256(root), before)

    def test_build_bytecode_policy_restores_environment_after_exception(self):
        identity = subprocess.check_output(
            ["git", "rev-parse", "HEAD"], cwd=self.project_dir, text=True
        ).strip()
        with patch.dict(os.environ):
            os.environ.pop("PYTHONDONTWRITEBYTECODE", None)
            with self.assertRaisesRegex(RuntimeError, "test failure"):
                with _deterministic_build_environment(
                    self.project_dir, self.environment, identity,
                    self.platform_archive, self.project_dir / "platformio.ini"
                ):
                    self.assertEqual(os.environ.get("PYTHONDONTWRITEBYTECODE"), "1")
                    raise RuntimeError("test failure")
            self.assertNotIn("PYTHONDONTWRITEBYTECODE", os.environ)

    def test_removes_a_stale_target_artifact_before_building(self):
        self.write_firmware()
        stale_firmware = (
            self.project_dir
            / ".pio"
            / "build"
            / self.environment
            / "firmware.elf"
        )

        def runner(command, cwd):
            self.assertFalse(stale_firmware.exists())
            self.write_firmware()
            return subprocess.CompletedProcess(command, 0)

        build_firmware(self.project_dir, self.environment, runner=runner)

    def test_removes_generated_sdkconfigs_once_and_marks_nested_build(self):
        defaults = self.project_dir / "sdkconfig.defaults"
        environment = self.project_dir / f"sdkconfig.{self.environment}"
        other = self.project_dir / f"sdkconfig.{self.other_environment}"
        defaults.write_text(GENERATED_CONFIG, encoding="utf-8")
        environment.write_text(GENERATED_CONFIG, encoding="utf-8")
        other.write_text(GENERATED_CONFIG, encoding="utf-8")
        calls = 0
        expected_source_date_epoch = subprocess.check_output(
            ["git", "show", "--no-patch", "--format=%ct", "HEAD"],
            cwd=self.project_dir,
            text=True,
        ).strip()
        observed_build_clocks = []

        def runner(command, cwd):
            nonlocal calls
            calls += 1
            self.assertEqual(os.environ.get("OPEN_BIKE_DETERMINISTIC_BUILD"), "1")
            self.assertEqual(os.environ.get("PYTHONDONTWRITEBYTECODE"), "1")
            isolated_git_config = Path(os.environ["GIT_CONFIG_GLOBAL"])
            self.assertEqual(isolated_git_config.read_text(encoding="utf-8"), "")
            self.assertEqual(os.environ.get("GIT_CONFIG_NOSYSTEM"), "1")
            self.assertEqual(os.environ.get("GIT_TERMINAL_PROMPT"), "0")
            self.assertEqual(
                os.environ.get("OPEN_BIKE_FIRMWARE_PIOARDUINO_REQUIREMENTS"),
                "/verified/pioarduino-root.txt",
            )
            self.assertEqual(
                os.environ.get("OPEN_BIKE_FIRMWARE_ESP_IDF_REQUIREMENTS"),
                "/verified/esp-idf.txt",
            )
            observed_build_clocks.append(
                (
                    os.environ.get("SOURCE_DATE_EPOCH"),
                    os.environ.get("OPEN_BIKE_BUILD_TIMESTAMP"),
                )
            )
            if calls == 1:
                self.assertFalse(defaults.exists())
                self.assertFalse(environment.exists())
                self.assertFalse(other.exists())
                defaults.write_text(GENERATED_CONFIG, encoding="utf-8")
                environment.write_text(GENERATED_CONFIG, encoding="utf-8")
                self.write_dummy()
            else:
                self.assertTrue(defaults.exists())
                self.assertTrue(environment.exists())
                self.write_firmware()
            return subprocess.CompletedProcess(command, 0)

        original = os.environ.get("OPEN_BIKE_DETERMINISTIC_BUILD")
        original_source_date_epoch = os.environ.get("SOURCE_DATE_EPOCH")
        os.environ["OPEN_BIKE_DETERMINISTIC_BUILD"] = "original"
        os.environ["SOURCE_DATE_EPOCH"] = "999"
        try:
            build_firmware(self.project_dir, self.environment, runner=runner)
        finally:
            self.assertEqual(
                os.environ.get("OPEN_BIKE_DETERMINISTIC_BUILD"), "original"
            )
            if original is None:
                os.environ.pop("OPEN_BIKE_DETERMINISTIC_BUILD", None)
            else:
                os.environ["OPEN_BIKE_DETERMINISTIC_BUILD"] = original
            self.assertEqual(os.environ.get("SOURCE_DATE_EPOCH"), "999")
            if original_source_date_epoch is None:
                os.environ.pop("SOURCE_DATE_EPOCH", None)
            else:
                os.environ["SOURCE_DATE_EPOCH"] = original_source_date_epoch

        self.assertEqual(calls, 2)
        self.assertEqual(
            observed_build_clocks,
            [
                (
                    expected_source_date_epoch,
                    build_timestamp_from_source_date_epoch(
                        expected_source_date_epoch
                    ),
                )
            ]
            * 2,
        )

    def test_sequential_profiles_keep_second_build_identity_exact(self):
        full_sha = self.initialize_git_repo()
        defaults = self.project_dir / "sdkconfig.defaults"
        first = self.project_dir / f"sdkconfig.{self.environment}"
        second = self.project_dir / f"sdkconfig.{self.other_environment}"

        def first_runner(command, cwd):
            defaults.write_text(GENERATED_CONFIG, encoding="utf-8")
            first.write_text(GENERATED_CONFIG, encoding="utf-8")
            self.write_firmware(self.environment)
            return subprocess.CompletedProcess(command, 0)

        build_firmware(self.project_dir, self.environment, runner=first_runner)
        self.assertTrue(first.is_file())

        def second_runner(command, cwd):
            self.assertFalse(defaults.exists())
            self.assertFalse(first.exists())
            defaults.write_text(GENERATED_CONFIG, encoding="utf-8")
            second.write_text(GENERATED_CONFIG, encoding="utf-8")
            allowed = recognized_generated_sdkconfigs(
                self.project_dir, self.other_environment
            )
            self.assertEqual(
                firmware_git_identity(
                    self.project_dir,
                    allowed_untracked_paths=allowed,
                ),
                full_sha,
            )
            self.write_firmware(self.other_environment)
            return subprocess.CompletedProcess(command, 0)

        build_firmware(
            self.project_dir,
            self.other_environment,
            runner=second_runner,
        )
        self.assertTrue(second.is_file())

    def test_repeated_build_preserves_validated_custom_core_cache(self):
        defaults = self.project_dir / "sdkconfig.defaults"
        current = self.project_dir / f"sdkconfig.{self.environment}"
        core = self.write_core_attestation()

        def first_runner(command, cwd):
            self.assertFalse(defaults.exists())
            self.write_core_attestation()
            defaults.write_text(GENERATED_CONFIG, encoding="utf-8")
            current.write_text(GENERATED_CONFIG, encoding="utf-8")
            self.write_firmware()
            return subprocess.CompletedProcess(command, 0)

        with patch.dict(os.environ, {"PLATFORMIO_CORE_DIR": str(core)}):
            build_firmware(self.project_dir, self.environment, runner=first_runner)

        def second_runner(command, cwd):
            self.assertTrue(defaults.exists())
            self.assertTrue(current.exists())
            self.assertFalse((self.project_dir / ".dummy").exists())
            current.write_text(GENERATED_CONFIG, encoding="utf-8")
            self.write_firmware()
            return subprocess.CompletedProcess(command, 0)

        with patch.dict(os.environ, {"PLATFORMIO_CORE_DIR": str(core)}):
            build_firmware(self.project_dir, self.environment, runner=second_runner)

    def test_upload_preserves_exact_identity_through_direct_flash(self):
        full_sha = self.initialize_git_repo()
        core = self.write_core_attestation().resolve()
        project_dir = self.project_dir.resolve()
        defaults = self.project_dir / "sdkconfig.defaults"
        current = self.project_dir / f"sdkconfig.{self.environment}"
        defaults.write_text(GENERATED_CONFIG, encoding="utf-8")
        current.write_text(GENERATED_CONFIG, encoding="utf-8")
        self.write_firmware()

        def runner(command, cwd):
            self.assertEqual(os.environ.get("OPEN_BIKE_DETERMINISTIC_BUILD"), "1")
            self.assertEqual(
                os.environ.get("OPEN_BIKE_EXPECTED_GIT_SHA"), full_sha
            )
            self.assertEqual(
                Path(os.environ["PLATFORMIO_PACKAGES_DIR"]),
                (core / "packages").resolve(),
            )
            self.assertEqual(
                tuple(command),
                (
                    str(core / "penv/bin/esptool"),
                    "--chip",
                    "esp32s3",
                    "--port",
                    "/dev/cu.test",
                    "--baud",
                    "460800",
                    "--before",
                    "default-reset",
                    "--after",
                    "hard-reset",
                    "write-flash",
                    "-z",
                    "--flash-mode",
                    "keep",
                    "--flash-freq",
                    "keep",
                    "--flash-size",
                    "keep",
                    "0x0",
                    str(
                        project_dir
                        / ".pio/build"
                        / self.environment
                        / "bootloader.bin"
                    ),
                    "0x8000",
                    str(
                        project_dir
                        / ".pio/build"
                        / self.environment
                        / "partitions.bin"
                    ),
                    "0xe000",
                    str(
                        core
                        / "packages/framework-arduinoespressif32/tools/partitions"
                        / "boot_app0.bin"
                    ),
                    "0x10000",
                    str(
                        project_dir
                        / ".pio/build"
                        / self.environment
                        / "firmware.bin"
                    ),
                ),
            )
            allowed = recognized_generated_sdkconfigs(
                self.project_dir, self.environment
            )
            self.assertEqual(
                firmware_git_identity(
                    self.project_dir,
                    allowed_untracked_paths=allowed,
                ),
                full_sha,
            )
            return subprocess.CompletedProcess(command, 0)

        with patch.dict(os.environ, {"PLATFORMIO_CORE_DIR": str(core)}):
            record_generated_sdkconfig_defaults(
                self.project_dir, self.environment
            )
            upload_firmware(
                self.project_dir,
                self.environment,
                "/dev/cu.test",
                runner=runner,
            )
        self.assertNotIn("OPEN_BIKE_DETERMINISTIC_BUILD", os.environ)

    def test_upload_requires_verified_artifact_and_propagates_failure(self):
        with self.assertRaisesRegex(BuildError, "verified real-target artifact"):
            upload_firmware(
                self.project_dir,
                self.environment,
                "/dev/cu.test",
                runner=lambda command, cwd: self.fail("runner must not be called"),
            )

        self.write_firmware()
        defaults = self.project_dir / "sdkconfig.defaults"
        current = self.project_dir / f"sdkconfig.{self.environment}"
        defaults.write_text(GENERATED_CONFIG, encoding="utf-8")
        current.write_text(GENERATED_CONFIG, encoding="utf-8")
        core = self.write_core_attestation()
        with patch.dict(os.environ, {"PLATFORMIO_CORE_DIR": str(core)}):
            record_generated_sdkconfig_defaults(
                self.project_dir, self.environment
            )
            with self.assertRaisesRegex(BuildError, "status 2"):
                upload_firmware(
                    self.project_dir,
                    self.environment,
                    "/dev/cu.test",
                    runner=lambda command, cwd: subprocess.CompletedProcess(
                        command, 2
                    ),
                )

    def test_upload_derives_app_offset_from_verified_partition_table(self):
        core = self.write_core_attestation().resolve()
        project_dir = self.project_dir.resolve()
        defaults = self.project_dir / "sdkconfig.defaults"
        defaults.write_text(GENERATED_CONFIG, encoding="utf-8")
        self.write_firmware()
        self.write_flash_plan(
            ota_data_offset="0xf000",
            app_offset="",
            flash_mode="dio",
        )
        self.write_partition_table(
            ota_data_offset=0xF000,
            app_offset=0x20000,
        )
        calls = []

        # A shifted table is not a registered layout; isolate offset derivation.
        with patch.dict(os.environ, {"PLATFORMIO_CORE_DIR": str(core)}), patch(
            "generated_sdkconfig._require_current_partition_layout"
        ):
            manifest_path = record_generated_sdkconfig_defaults(
                self.project_dir, self.environment
            )
            upload_firmware(
                self.project_dir,
                self.environment,
                "/dev/cu.test",
                runner=lambda command, cwd: (
                    calls.append(tuple(command))
                    or subprocess.CompletedProcess(command, 0)
                ),
            )

        self.assertEqual(len(calls), 1)
        command = calls[0]
        boot_app0 = str(
            core
            / "packages/framework-arduinoespressif32/tools/partitions"
            / "boot_app0.bin"
        )
        firmware = str(
            project_dir
            / ".pio/build"
            / self.environment
            / "firmware.bin"
        )
        self.assertEqual(command[command.index(boot_app0) - 1], "0xf000")
        self.assertEqual(command[command.index(firmware) - 1], "0x20000")
        self.assertEqual(command[command.index("--flash-mode") + 1], "keep")
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        self.assertEqual(
            manifest["flashPlan"]["platformioFlashParameters"]["mode"],
            "dio",
        )
        self.assertEqual(manifest["flashPlan"]["platformioAppOffset"], "")
        self.assertEqual(
            manifest["flashPlan"]["applicationOffsetSource"],
            "partition-table",
        )
        self.assertNotIn("nobuild", command)
        self.assertNotIn("upload", command)

    def test_attestation_canonicalizes_platformio_flash_offsets(self):
        core = self.write_core_attestation().resolve()
        defaults = self.project_dir / "sdkconfig.defaults"
        defaults.write_text(GENERATED_CONFIG, encoding="utf-8")
        self.write_firmware()
        plan_path = (
            self.project_dir
            / ".pio/build"
            / self.environment
            / FLASH_PLAN_FILENAME
        )
        plan = json.loads(plan_path.read_text(encoding="utf-8"))
        plan["images"][0]["offset"] = "0x0000"
        image_tail = [
            value
            for image in plan["images"]
            for value in (image["offset"], image["path"])
        ]
        plan["command"][-len(image_tail) :] = image_tail
        plan_path.write_text(json.dumps(plan) + "\n", encoding="utf-8")

        with patch.dict(os.environ, {"PLATFORMIO_CORE_DIR": str(core)}):
            manifest_path = record_generated_sdkconfig_defaults(
                self.project_dir, self.environment
            )

        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        flash_plan = manifest["flashPlan"]
        self.assertEqual(flash_plan["images"][0]["offset"], "0x0")
        self.assertEqual(flash_plan["command"][-8], "0x0")

    def test_attestation_rejects_platformio_app_offset_mismatch(self):
        core = self.write_core_attestation()
        defaults = self.project_dir / "sdkconfig.defaults"
        defaults.write_text(GENERATED_CONFIG, encoding="utf-8")
        self.write_firmware()
        self.write_flash_plan(app_offset="0x20000")

        with patch.dict(
            os.environ, {"PLATFORMIO_CORE_DIR": str(core)}
        ), self.assertRaisesRegex(
            GeneratedSdkconfigError, "does not match the verified partition table"
        ):
            record_generated_sdkconfig_defaults(
                self.project_dir, self.environment
            )

    def test_attestation_rejects_firmware_larger_than_app_partition(self):
        core = self.write_core_attestation()
        defaults = self.project_dir / "sdkconfig.defaults"
        defaults.write_text(GENERATED_CONFIG, encoding="utf-8")
        self.write_firmware()
        self.write_partition_table(app_size=1)

        with patch.dict(
            os.environ, {"PLATFORMIO_CORE_DIR": str(core)}
        ), self.assertRaisesRegex(
            GeneratedSdkconfigError, "exceeds its application partition"
        ):
            record_generated_sdkconfig_defaults(
                self.project_dir, self.environment
            )

    def test_attestation_rejects_production_firmware_without_size_reserve(self):
        production = f"{self.environment}_PRODUCTION"
        with (self.project_dir / "platformio.ini").open(
            "a", encoding="utf-8"
        ) as config:
            config.write(f"[env:{production}]\nplatform = test\n")
        self.initialize_git_repo()
        core = self.write_core_attestation(production)
        defaults = self.project_dir / "sdkconfig.defaults"
        defaults.write_text(GENERATED_CONFIG, encoding="utf-8")
        self.write_firmware(production)
        firmware = (
            self.project_dir / ".pio" / "build" / production / "firmware.bin"
        )
        firmware.write_bytes(
            b"x" * (PRODUCTION_SLOT_BYTES - PRODUCTION_APPLICATION_RESERVE_BYTES + 1)
        )

        with patch.dict(
            os.environ, {"PLATFORMIO_CORE_DIR": str(core)}
        ), self.assertRaisesRegex(
            GeneratedSdkconfigError,
            f"required {PRODUCTION_APPLICATION_RESERVE_BYTES}-byte "
            "application reserve",
        ):
            record_generated_sdkconfig_defaults(self.project_dir, production)

    def test_attestation_accepts_exact_production_firmware_size_reserve(self):
        production = f"{self.environment}_PRODUCTION"
        with (self.project_dir / "platformio.ini").open(
            "a", encoding="utf-8"
        ) as config:
            config.write(f"[env:{production}]\nplatform = test\n")
        self.initialize_git_repo()
        core = self.write_core_attestation(production)
        defaults = self.project_dir / "sdkconfig.defaults"
        defaults.write_text(GENERATED_CONFIG, encoding="utf-8")
        self.write_firmware(production)
        firmware = (
            self.project_dir / ".pio" / "build" / production / "firmware.bin"
        )
        firmware.write_bytes(
            b"x" * (PRODUCTION_SLOT_BYTES - PRODUCTION_APPLICATION_RESERVE_BYTES)
        )

        with patch.dict(os.environ, {"PLATFORMIO_CORE_DIR": str(core)}):
            record_generated_sdkconfig_defaults(self.project_dir, production)

    def test_attestation_rejects_qualification_without_same_size_reserve(self):
        production = f"{self.environment}_LIFECYCLE_QUALIFICATION"
        with (self.project_dir / "platformio.ini").open(
            "a", encoding="utf-8"
        ) as config:
            config.write(f"[env:{production}]\nplatform = test\n")
        self.initialize_git_repo()
        core = self.write_core_attestation(production)
        defaults = self.project_dir / "sdkconfig.defaults"
        defaults.write_text(GENERATED_CONFIG, encoding="utf-8")
        self.write_firmware(production)
        firmware = (
            self.project_dir / ".pio" / "build" / production / "firmware.bin"
        )
        firmware.write_bytes(
            b"x" * (PRODUCTION_SLOT_BYTES - PRODUCTION_APPLICATION_RESERVE_BYTES + 1)
        )

        with patch.dict(
            os.environ, {"PLATFORMIO_CORE_DIR": str(core)}
        ), self.assertRaisesRegex(
            GeneratedSdkconfigError,
            f"required {PRODUCTION_APPLICATION_RESERVE_BYTES}-byte "
            "application reserve",
        ):
            record_generated_sdkconfig_defaults(self.project_dir, production)

    def test_attestation_accepts_exact_qualification_size_reserve(self):
        production = f"{self.environment}_LIFECYCLE_QUALIFICATION"
        with (self.project_dir / "platformio.ini").open(
            "a", encoding="utf-8"
        ) as config:
            config.write(f"[env:{production}]\nplatform = test\n")
        self.initialize_git_repo()
        core = self.write_core_attestation(production)
        defaults = self.project_dir / "sdkconfig.defaults"
        defaults.write_text(GENERATED_CONFIG, encoding="utf-8")
        self.write_firmware(production)
        firmware = (
            self.project_dir / ".pio" / "build" / production / "firmware.bin"
        )
        firmware.write_bytes(
            b"x" * (PRODUCTION_SLOT_BYTES - PRODUCTION_APPLICATION_RESERVE_BYTES)
        )

        with patch.dict(os.environ, {"PLATFORMIO_CORE_DIR": str(core)}):
            record_generated_sdkconfig_defaults(self.project_dir, production)

    def _production_attestation_inputs(self):
        production = f"{self.environment}_PRODUCTION"
        with (self.project_dir / "platformio.ini").open(
            "a", encoding="utf-8"
        ) as config:
            config.write(f"[env:{production}]\nplatform = test\n")
        self.initialize_git_repo()
        core = self.write_core_attestation(production)
        (self.project_dir / "sdkconfig.defaults").write_text(
            GENERATED_CONFIG, encoding="utf-8"
        )
        self.write_firmware(production)
        return production, core

    def test_attestation_rejects_legacy_and_unknown_partition_layouts(self):
        production, core = self._production_attestation_inputs()
        legacy = PARTITION_LAYOUTS.legacy("production")
        shifted_ffat = [
            partition_layouts.Partition(
                p.name, p.type, p.subtype, p.offset, p.size - 0x1000
            )
            if p.name == "ffat"
            else p
            for p in PARTITION_LAYOUTS.current("production").partitions
        ]
        for label, table in (
            ("legacy", legacy.table_bytes()),
            ("unknown", partition_layouts.encode_table(shifted_ffat)),
        ):
            with self.subTest(label):
                (
                    self.project_dir / ".pio/build" / production / "partitions.bin"
                ).write_bytes(table)
                with patch.dict(
                    os.environ, {"PLATFORMIO_CORE_DIR": str(core)}
                ), self.assertRaisesRegex(
                    GeneratedSdkconfigError, "not a current layout"
                ):
                    record_generated_sdkconfig_defaults(
                        self.project_dir, production
                    )

    def test_attestation_rejects_development_layout_for_production(self):
        production, core = self._production_attestation_inputs()
        self.write_partition_table(
            production, layout=PARTITION_LAYOUTS.current("development")
        )
        with patch.dict(
            os.environ, {"PLATFORMIO_CORE_DIR": str(core)}
        ), self.assertRaisesRegex(
            GeneratedSdkconfigError, "current production partition layout"
        ):
            record_generated_sdkconfig_defaults(self.project_dir, production)

    def test_attestation_rejects_image_beyond_reserve_of_current_slots(self):
        production, core = self._production_attestation_inputs()
        firmware = (
            self.project_dir / ".pio" / "build" / production / "firmware.bin"
        )
        # Fits a 4 MiB slot but would not keep the reserve: always rejected.
        firmware.write_bytes(
            b"x" * (PRODUCTION_SLOT_BYTES - PRODUCTION_APPLICATION_RESERVE_BYTES + 1)
        )
        with patch.dict(
            os.environ, {"PLATFORMIO_CORE_DIR": str(core)}
        ), self.assertRaisesRegex(GeneratedSdkconfigError, "application reserve"):
            record_generated_sdkconfig_defaults(self.project_dir, production)
        self.assertEqual(PRODUCTION_SLOT_BYTES, 0x400000)

    def test_upload_replays_and_attests_additional_platformio_images(self):
        core = self.write_core_attestation().resolve()
        defaults = self.project_dir / "sdkconfig.defaults"
        defaults.write_text(GENERATED_CONFIG, encoding="utf-8")
        self.write_firmware()
        extra_image = (
            self.project_dir.resolve()
            / ".pio/build"
            / self.environment
            / "recovery.bin"
        )
        self.write_flash_plan(
            extra_images=(("0x310000", extra_image, b"recovery image"),)
        )
        calls = []

        with patch.dict(os.environ, {"PLATFORMIO_CORE_DIR": str(core)}):
            record_generated_sdkconfig_defaults(
                self.project_dir, self.environment
            )
            upload_firmware(
                self.project_dir,
                self.environment,
                "/dev/cu.test",
                runner=lambda command, cwd: (
                    calls.append(tuple(command))
                    or subprocess.CompletedProcess(command, 0)
                ),
            )
            extra_image.write_bytes(b"changed recovery image")
            with self.assertRaisesRegex(BuildError, "flash plan changed"):
                upload_firmware(
                    self.project_dir,
                    self.environment,
                    "/dev/cu.test",
                    runner=lambda command, cwd: self.fail(
                        "runner must not be called"
                    ),
                )

        self.assertEqual(len(calls), 1)
        self.assertIn("0x310000", calls[0])
        self.assertIn(str(extra_image), calls[0])

    def test_upload_refuses_a_flash_plan_changed_after_attestation(self):
        core = self.write_core_attestation()
        defaults = self.project_dir / "sdkconfig.defaults"
        defaults.write_text(GENERATED_CONFIG, encoding="utf-8")
        self.write_firmware()

        with patch.dict(os.environ, {"PLATFORMIO_CORE_DIR": str(core)}):
            record_generated_sdkconfig_defaults(
                self.project_dir, self.environment
            )
            self.write_flash_plan(flash_mode="dio")
            output = StringIO()
            with self.assertRaisesRegex(BuildError, "flash plan changed"), redirect_stdout(
                output
            ):
                upload_firmware(
                    self.project_dir,
                    self.environment,
                    "/dev/cu.test",
                    runner=lambda command, cwd: self.fail(
                        "runner must not be called"
                    ),
                )
        self.assertNotIn("FIRMWARE_UPLOAD_PROVENANCE", output.getvalue())

    def test_attestation_rejects_duplicate_or_overlapping_flash_ranges(self):
        core = self.write_core_attestation()
        defaults = self.project_dir / "sdkconfig.defaults"
        defaults.write_text(GENERATED_CONFIG, encoding="utf-8")

        for offset, expected_error in (
            ("0x0", "duplicate or out-of-range"),
            ("0x1", "overlapping images"),
        ):
            with self.subTest(offset=offset):
                self.write_firmware()
                plan_path = (
                    self.project_dir
                    / ".pio/build"
                    / self.environment
                    / FLASH_PLAN_FILENAME
                )
                plan = json.loads(plan_path.read_text(encoding="utf-8"))
                plan["images"][1]["offset"] = offset
                image_tail = [
                    value
                    for image in plan["images"]
                    for value in (image["offset"], image["path"])
                ]
                plan["command"][-len(image_tail) :] = image_tail
                plan_path.write_text(json.dumps(plan) + "\n", encoding="utf-8")

                with patch.dict(
                    os.environ, {"PLATFORMIO_CORE_DIR": str(core)}
                ), self.assertRaisesRegex(
                    GeneratedSdkconfigError, expected_error
                ):
                    record_generated_sdkconfig_defaults(
                        self.project_dir, self.environment
                    )

    def test_attestation_rejects_a_command_not_matching_its_image_set(self):
        core = self.write_core_attestation()
        defaults = self.project_dir / "sdkconfig.defaults"
        defaults.write_text(GENERATED_CONFIG, encoding="utf-8")
        self.write_firmware()
        plan_path = (
            self.project_dir
            / ".pio/build"
            / self.environment
            / FLASH_PLAN_FILENAME
        )
        plan = json.loads(plan_path.read_text(encoding="utf-8"))
        plan["command"][-1] = str(self.project_dir / "unattested.bin")
        plan_path.write_text(json.dumps(plan) + "\n", encoding="utf-8")

        with patch.dict(
            os.environ, {"PLATFORMIO_CORE_DIR": str(core)}
        ), self.assertRaisesRegex(GeneratedSdkconfigError, "exactly match"):
            record_generated_sdkconfig_defaults(
                self.project_dir, self.environment
            )

    def test_attestation_rejects_unattested_or_mutating_command_arguments(self):
        core = self.write_core_attestation()
        defaults = self.project_dir / "sdkconfig.defaults"
        defaults.write_text(GENERATED_CONFIG, encoding="utf-8")

        for mutation, expected_error in (
            ("undeclared-image", "unsupported argument"),
            ("header-rewrite", "may rewrite"),
        ):
            with self.subTest(mutation=mutation):
                self.write_firmware()
                plan_path = (
                    self.project_dir
                    / ".pio/build"
                    / self.environment
                    / FLASH_PLAN_FILENAME
                )
                plan = json.loads(plan_path.read_text(encoding="utf-8"))
                if mutation == "undeclared-image":
                    image_tail_size = len(plan["images"]) * 2
                    plan["command"][-image_tail_size:-image_tail_size] = [
                        "0x700000",
                        "/definitely/not/attested.bin",
                    ]
                else:
                    mode_index = plan["command"].index("--flash-mode")
                    plan["command"][mode_index + 1] = "qio"
                plan_path.write_text(
                    json.dumps(plan) + "\n", encoding="utf-8"
                )

                with patch.dict(
                    os.environ, {"PLATFORMIO_CORE_DIR": str(core)}
                ), self.assertRaisesRegex(
                    GeneratedSdkconfigError, expected_error
                ):
                    record_generated_sdkconfig_defaults(
                        self.project_dir, self.environment
                    )

    def test_upload_allows_environment_config_absent_in_verified_build(self):
        core = self.write_core_attestation()
        defaults = self.project_dir / "sdkconfig.defaults"
        defaults.write_text(GENERATED_CONFIG, encoding="utf-8")
        self.write_firmware()
        calls = []

        with patch.dict(os.environ, {"PLATFORMIO_CORE_DIR": str(core)}):
            record_generated_sdkconfig_defaults(
                self.project_dir, self.environment
            )
            upload_firmware(
                self.project_dir,
                self.environment,
                "/dev/cu.test",
                runner=lambda command, cwd: (
                    calls.append((tuple(command), cwd))
                    or subprocess.CompletedProcess(command, 0)
                ),
            )

        self.assertEqual(len(calls), 1)

    def test_upload_clears_private_global_library_and_board_overrides(self):
        core = self.write_core_attestation()
        defaults = self.project_dir / "sdkconfig.defaults"
        defaults.write_text(GENERATED_CONFIG, encoding="utf-8")
        self.write_firmware()
        calls = []

        with patch.dict(os.environ, {"PLATFORMIO_CORE_DIR": str(core)}):
            record_generated_sdkconfig_defaults(
                self.project_dir, self.environment
            )
            injected_global = core / "lib/Injected/src/injected.cpp"
            injected_global.parent.mkdir(parents=True)
            injected_global.write_text("unattested source\n", encoding="utf-8")
            injected_board = core / "boards/esp32-s3-devkitc-1.json"
            injected_board.write_text("{}\n", encoding="utf-8")

            upload_firmware(
                self.project_dir,
                self.environment,
                "/dev/cu.test",
                runner=lambda command, cwd: (
                    self.assertFalse(injected_global.exists())
                    or self.assertFalse(injected_board.exists())
                    or calls.append((tuple(command), cwd))
                    or subprocess.CompletedProcess(command, 0)
                ),
            )

        self.assertEqual(len(calls), 1)

    def test_upload_refuses_environment_config_appearing_after_build(self):
        core = self.write_core_attestation()
        defaults = self.project_dir / "sdkconfig.defaults"
        current = self.project_dir / f"sdkconfig.{self.environment}"
        defaults.write_text(GENERATED_CONFIG, encoding="utf-8")
        self.write_firmware()
        current.unlink()

        with patch.dict(os.environ, {"PLATFORMIO_CORE_DIR": str(core)}):
            record_generated_sdkconfig_defaults(
                self.project_dir, self.environment
            )
            current.write_text(GENERATED_CONFIG, encoding="utf-8")
            with self.assertRaisesRegex(BuildError, "appeared after"):
                upload_firmware(
                    self.project_dir,
                    self.environment,
                    "/dev/cu.test",
                    runner=lambda command, cwd: self.fail(
                        "runner must not be called"
                    ),
                )

    def test_upload_refuses_generated_config_changed_after_build(self):
        core = self.write_core_attestation()
        defaults = self.project_dir / "sdkconfig.defaults"
        current = self.project_dir / f"sdkconfig.{self.environment}"
        defaults.write_text(GENERATED_CONFIG, encoding="utf-8")
        current.write_text(GENERATED_CONFIG, encoding="utf-8")
        self.write_firmware()

        with patch.dict(os.environ, {"PLATFORMIO_CORE_DIR": str(core)}):
            record_generated_sdkconfig_defaults(
                self.project_dir, self.environment
            )
            defaults.write_text(
                GENERATED_CONFIG + "CONFIG_CHANGED_AFTER_BUILD=y\n",
                encoding="utf-8",
            )
            with self.assertRaisesRegex(BuildError, "changed after the verified"):
                upload_firmware(
                    self.project_dir,
                    self.environment,
                    "/dev/cu.test",
                    runner=lambda command, cwd: self.fail(
                        "runner must not be called"
                    ),
                )

    def test_upload_refuses_modified_flash_artifacts(self):
        core = self.write_core_attestation()
        defaults = self.project_dir / "sdkconfig.defaults"
        defaults.write_text(GENERATED_CONFIG, encoding="utf-8")
        with patch.dict(os.environ, {"PLATFORMIO_CORE_DIR": str(core)}):
            for artifact in ("firmware.bin", "bootloader.bin", "partitions.bin"):
                with self.subTest(artifact=artifact):
                    self.write_firmware()
                    record_generated_sdkconfig_defaults(
                        self.project_dir, self.environment
                    )
                    artifact_path = (
                        self.project_dir / ".pio/build" / self.environment / artifact
                    )
                    artifact_path.write_bytes(b"replaced flash image")
                    with self.assertRaisesRegex(BuildError, "artifact changed"):
                        upload_firmware(
                            self.project_dir,
                            self.environment,
                            "/dev/cu.test",
                            runner=lambda command, cwd: self.fail(
                                "runner must not be called"
                            ),
                        )

    def test_upload_refuses_environment_config_changed_after_build(self):
        core = self.write_core_attestation()
        defaults = self.project_dir / "sdkconfig.defaults"
        current = self.project_dir / f"sdkconfig.{self.environment}"
        defaults.write_text(GENERATED_CONFIG, encoding="utf-8")
        current.write_text(GENERATED_CONFIG, encoding="utf-8")
        self.write_firmware()

        with patch.dict(os.environ, {"PLATFORMIO_CORE_DIR": str(core)}):
            record_generated_sdkconfig_defaults(
                self.project_dir, self.environment
            )
            current.write_text(
                GENERATED_CONFIG + "CONFIG_CHANGED_AFTER_BUILD=y\n",
                encoding="utf-8",
            )
            with self.assertRaisesRegex(BuildError, "environment SDK.*changed"):
                upload_firmware(
                    self.project_dir,
                    self.environment,
                    "/dev/cu.test",
                    runner=lambda command, cwd: self.fail(
                        "runner must not be called"
                    ),
                )

    def test_cli_rejects_an_explicit_empty_upload_port(self):
        errors = StringIO()
        with patch("build_firmware.build_firmware") as mocked_build:
            with redirect_stderr(errors):
                result = main(
                    [
                        self.environment,
                        "--project-dir",
                        str(self.project_dir),
                        "--upload-port=",
                    ],
                    runtime_handoff=lambda _argv, _project: None,
                )

        self.assertEqual(result, 1)
        mocked_build.assert_called_once()
        self.assertIn("upload port must not be empty", errors.getvalue())

    def test_cli_upload_only_skips_build_and_resolves_device_serial_late(self):
        with patch("build_firmware.build_firmware") as mocked_build, patch(
            "build_firmware.upload_firmware"
        ) as mocked_upload:
            result = main(
                [
                    self.environment,
                    "--project-dir",
                    str(self.project_dir),
                    "--upload-only",
                    "--device-serial",
                    "3C:DC:75:6E:F0:10",
                    "--device-timeout",
                    "12.5",
                ],
                runtime_handoff=lambda _argv, _project: None,
            )

        self.assertEqual(result, 0)
        mocked_build.assert_not_called()
        mocked_upload.assert_called_once_with(
            self.project_dir,
            self.environment,
            None,
            device_serial="3C:DC:75:6E:F0:10",
            device_timeout=12.5,
        )

    def test_cli_upload_only_requires_a_device_selector(self):
        errors = StringIO()
        with patch("build_firmware.build_firmware") as mocked_build, patch(
            "build_firmware.upload_firmware"
        ) as mocked_upload, redirect_stderr(errors):
            result = main(
                [
                    self.environment,
                    "--project-dir",
                    str(self.project_dir),
                    "--upload-only",
                ],
                runtime_handoff=lambda _argv, _project: None,
            )

        self.assertEqual(result, 1)
        mocked_build.assert_not_called()
        mocked_upload.assert_not_called()
        self.assertIn("requires --upload-port or --device-serial", errors.getvalue())

    def test_cli_routes_factory_output_through_the_build_helper(self):
        production = f"{self.environment}_PRODUCTION"
        output_dir = self.project_dir / "factory-output"
        with patch("build_firmware.build_firmware") as mocked_build:
            result = main(
                [
                    production,
                    "--project-dir",
                    str(self.project_dir),
                    "--factory-output-dir",
                    str(output_dir),
                ],
                runtime_handoff=lambda _argv, _project: None,
            )

        self.assertEqual(0, result)
        mocked_build.assert_called_once_with(
            self.project_dir,
            production,
            pio_command="unit-test-pio",
            factory_output_dir=output_dir,
        )

    def test_qualification_cannot_be_factory_packaged(self):
        qualification = f"{self.environment}_LIFECYCLE_QUALIFICATION"
        with (self.project_dir / "platformio.ini").open("a", encoding="utf-8") as config:
            config.write(f"[env:{qualification}]\nplatform = test\n")
        self.initialize_git_repo()
        with self.assertRaisesRegex(BuildError, "factory output requires"):
            build_firmware(self.project_dir, qualification,
                           factory_output_dir=self.project_dir / "factory-output")

    def test_cli_rejects_factory_output_with_upload(self):
        errors = StringIO()
        with patch("build_firmware.build_firmware") as mocked_build, patch(
            "build_firmware.upload_firmware"
        ) as mocked_upload, redirect_stderr(errors):
            result = main(
                [
                    f"{self.environment}_PRODUCTION",
                    "--project-dir",
                    str(self.project_dir),
                    "--factory-output-dir",
                    str(self.project_dir / "factory-output"),
                    "--upload-port",
                    "/dev/cu.test",
                ],
                runtime_handoff=lambda _argv, _project: None,
            )

        self.assertEqual(1, result)
        mocked_build.assert_not_called()
        mocked_upload.assert_not_called()
        self.assertIn("cannot be combined", errors.getvalue())

    def test_cli_runtime_check_reports_locked_handoff_without_building(self):
        output = StringIO()
        provenance = types.SimpleNamespace(
            target="macos-arm64-cp313",
            lock_set_id="firmware-runtime-test-1",
        )
        with patch.dict(
            os.environ,
            {
                "OPEN_BIKE_FIRMWARE_RUNTIME_BOOTSTRAP_MS": "101",
                "OPEN_BIKE_FIRMWARE_RUNTIME_SHARED_MS": "11",
                "OPEN_BIKE_FIRMWARE_RUNTIME_HYDRATION_MS": "22",
                "OPEN_BIKE_FIRMWARE_RUNTIME_VERIFICATION_MS": "33",
            },
        ), patch("build_firmware.build_firmware") as mocked_build, redirect_stdout(
            output
        ):
            result = main(
                [
                    self.environment,
                    "--project-dir",
                    str(self.project_dir),
                    "--runtime-check-only",
                ],
                runtime_handoff=lambda _argv, _project: provenance,
            )

        self.assertEqual(0, result)
        mocked_build.assert_not_called()
        self.assertIn("FIRMWARE_RUNTIME_CHECK schema=1", output.getvalue())
        self.assertIn("bootstrapMs=101", output.getvalue())
        self.assertIn("verificationMs=33", output.getvalue())

    def test_cli_device_name_rejects_family_mismatch_before_build(self):
        registry = (self.project_dir / "devices.json").resolve()
        registry.write_text(
            json.dumps(
                {
                    "schema": 1,
                    "devices": [
                        {
                            "nickname": "desk-206",
                            "boardFamily": "WAVESHARE_AMOLED_206",
                            "serialNumber": "SERIAL-206",
                            "updatedAt": "2026-08-10T00:00:00Z",
                        }
                    ],
                }
            ),
            encoding="utf-8",
        )
        registry.chmod(0o600)
        errors = StringIO()
        handoffs = []
        with patch("build_firmware.build_firmware") as mocked_build, patch(
            "build_firmware.upload_firmware"
        ) as mocked_upload, redirect_stderr(errors):
            result = main(
                [
                    self.environment,
                    "--project-dir", str(self.project_dir),
                    "--device-name", "desk-206",
                    "--device-registry", str(registry),
                ],
                runtime_handoff=lambda argv, project: handoffs.append(
                    (argv, project)
                ),
            )
        self.assertEqual(result, 1)
        self.assertEqual(len(handoffs), 1)
        mocked_build.assert_not_called()
        mocked_upload.assert_not_called()
        self.assertIn("enrolled as WAVESHARE_AMOLED_206", errors.getvalue())

    def test_cli_device_name_passes_enrolled_serial_and_context_to_upload(self):
        registry = (self.project_dir / "devices.json").resolve()
        registry.write_text(
            json.dumps(
                {
                    "schema": 1,
                    "devices": [
                        {
                            "nickname": "desk-175",
                            "boardFamily": "WAVESHARE_AMOLED_175",
                            "serialNumber": "SERIAL-175",
                            "updatedAt": "2026-08-10T00:00:00Z",
                        }
                    ],
                }
            ),
            encoding="utf-8",
        )
        registry.chmod(0o600)
        with patch("build_firmware.build_firmware") as mocked_build, patch(
            "build_firmware.upload_firmware"
        ) as mocked_upload:
            result = main(
                [
                    self.environment,
                    "--project-dir", str(self.project_dir),
                    "--device-name", "desk-175",
                    "--device-registry", str(registry),
                ],
                runtime_handoff=lambda _argv, _project: None,
            )
        self.assertEqual(result, 0)
        mocked_build.assert_called_once()
        upload_arguments = mocked_upload.call_args
        self.assertEqual(upload_arguments.kwargs["device_serial"], "SERIAL-175")
        self.assertEqual(
            upload_arguments.kwargs["device_entry"].nickname, "desk-175"
        )

    def test_upload_device_serial_binds_the_resolved_port(self):
        core = self.write_core_attestation()
        defaults = self.project_dir / "sdkconfig.defaults"
        defaults.write_text(GENERATED_CONFIG, encoding="utf-8")
        self.write_firmware()
        calls = []

        with patch.dict(os.environ, {"PLATFORMIO_CORE_DIR": str(core)}):
            record_generated_sdkconfig_defaults(
                self.project_dir, self.environment
            )
            with patch(
                "build_firmware._resolved_device_port",
                return_value="/dev/cu.renumbered",
            ) as mocked_resolver:
                upload_firmware(
                    self.project_dir,
                    self.environment,
                    device_serial="3C:DC:75:6E:F0:10",
                    device_timeout=7,
                    runner=lambda command, cwd: (
                        calls.append(tuple(command))
                        or subprocess.CompletedProcess(command, 0)
                    ),
                )

        mocked_resolver.assert_called_once()
        self.assertEqual(
            mocked_resolver.call_args.args[1]["environment"], self.environment
        )
        self.assertEqual(len(calls), 1)
        self.assertIn("/dev/cu.renumbered", calls[0])
        self.assertNotIn(FLASH_PLAN_PORT_PLACEHOLDER, calls[0])

    def test_failed_upload_keeps_attested_environment_retryable(self):
        core = self.write_core_attestation()
        defaults = self.project_dir / "sdkconfig.defaults"
        defaults.write_text(GENERATED_CONFIG, encoding="utf-8")
        self.write_firmware()
        results = iter((2, 0))

        def runner(command, cwd):
            self.assertEqual(os.environ.get("PYTHONDONTWRITEBYTECODE"), "1")
            return subprocess.CompletedProcess(command, next(results))

        os.environ.pop("PYTHONDONTWRITEBYTECODE", None)
        with patch.dict(os.environ, {"PLATFORMIO_CORE_DIR": str(core)}):
            record_generated_sdkconfig_defaults(
                self.project_dir, self.environment
            )
            with self.assertRaisesRegex(BuildError, "status 2"):
                upload_firmware(
                    self.project_dir,
                    self.environment,
                    "/dev/cu.missing",
                    runner=runner,
                )
            upload_firmware(
                self.project_dir,
                self.environment,
                "/dev/cu.returned",
                runner=runner,
            )

        self.assertNotIn("PYTHONDONTWRITEBYTECODE", os.environ)

    def test_private_device_resolver_output_is_validated(self):
        core = self.write_core_attestation()
        private_python = core / "penv/bin/python"
        private_python.write_text("#!/bin/sh\n", encoding="utf-8")
        private_python.chmod(0o755)
        resolver = self.project_dir / "tools/resolve_upload_port.py"
        resolver.parent.mkdir(exist_ok=True)
        resolver.write_text("# resolver\n", encoding="utf-8")
        manifest = {
            "environment": self.environment,
            "coreAttestation": {"coreDir": str(core.resolve())},
        }
        calls = []

        def runner(command, **kwargs):
            calls.append((tuple(command), kwargs))
            return subprocess.CompletedProcess(
                command,
                0,
                stdout=json.dumps(
                    {
                        "schema": 1,
                        "port": "/dev/cu.current",
                        "serialNumber": "3c:dc:75:6e:f0:10",
                    }
                ),
                stderr="",
            )

        port = _resolved_device_port(
            self.project_dir,
            manifest,
            "3C:DC:75:6E:F0:10",
            9,
            runner=runner,
        )

        self.assertEqual(port, "/dev/cu.current")
        self.assertEqual(len(calls), 1)
        self.assertEqual(calls[0][0][0], str(private_python.resolve()))
        self.assertEqual(calls[0][0][-1], "9")
        self.assertTrue(calls[0][1]["capture_output"])
        self.assertTrue(calls[0][1]["text"])

    def test_refuses_unrecognized_sdkconfig_before_running_platformio(self):
        config = self.project_dir / f"sdkconfig.{self.environment}"
        config.write_text("CONFIG_PM_ENABLE=n\n", encoding="utf-8")

        with self.assertRaisesRegex(BuildError, "unrecognized SDK configuration"):
            build_firmware(
                self.project_dir,
                self.environment,
                runner=lambda command, cwd: self.fail("runner must not be called"),
            )

        self.assertEqual(config.read_text(encoding="utf-8"), "CONFIG_PM_ENABLE=n\n")

    def test_restores_deterministic_marker_after_build_failure(self):
        os.environ.pop("OPEN_BIKE_DETERMINISTIC_BUILD", None)

        with self.assertRaises(BuildError):
            build_firmware(
                self.project_dir,
                self.environment,
                runner=lambda command, cwd: subprocess.CompletedProcess(command, 2),
            )

        self.assertNotIn("OPEN_BIKE_DETERMINISTIC_BUILD", os.environ)

    def test_failed_build_does_not_record_a_custom_core_cache(self):
        defaults = self.project_dir / "sdkconfig.defaults"
        core = self.write_core_attestation()

        def runner(command, cwd):
            defaults.write_text(GENERATED_CONFIG, encoding="utf-8")
            return subprocess.CompletedProcess(command, 2)

        with patch.dict(os.environ, {"PLATFORMIO_CORE_DIR": str(core)}):
            with self.assertRaises(BuildError):
                build_firmware(
                    self.project_dir,
                    self.environment,
                    runner=runner,
                )

        self.assertFalse(
            (
                self.project_dir
                / ".pio/open-bike-build/builds/WAVESHARE_AMOLED_175/current.json"
            ).exists()
        )

    def test_stops_when_custom_core_bootstrap_does_not_converge(self):
        calls = []

        def runner(command, cwd):
            calls.append(tuple(command))
            self.write_dummy()
            return subprocess.CompletedProcess(command, 0)

        with self.assertRaisesRegex(BuildError, "did not converge"):
            build_firmware(
                self.project_dir,
                self.environment,
                max_passes=2,
                runner=runner,
            )

        self.assertEqual(len(calls), 2)

    def test_refuses_to_remove_an_unrecognized_dummy_directory(self):
        dummy_dir = self.project_dir / ".dummy"
        dummy_dir.mkdir()
        (dummy_dir / "important.txt").write_text("keep me", encoding="utf-8")

        with self.assertRaisesRegex(BuildError, "refusing to remove"):
            build_firmware(
                self.project_dir,
                self.environment,
                runner=lambda command, cwd: self.fail("runner must not be called"),
            )

        self.assertEqual(
            (dummy_dir / "important.txt").read_text(encoding="utf-8"), "keep me"
        )

    def test_rejects_unknown_or_unsafe_environment_names(self):
        with self.assertRaisesRegex(BuildError, "invalid PlatformIO environment"):
            build_firmware(
                self.project_dir,
                "../outside",
                runner=lambda command, cwd: self.fail("runner must not be called"),
            )
        with self.assertRaisesRegex(BuildError, "unknown PlatformIO environment"):
            build_firmware(
                self.project_dir,
                "UNKNOWN",
                runner=lambda command, cwd: self.fail("runner must not be called"),
            )

    def test_rejects_ambient_source_and_build_overrides(self):
        for key, value in (
            ("PLATFORMIO_SRC_DIR", "/tmp/external-source"),
            ("PLATFORMIO_EXTRA_SCRIPTS", "pre:/tmp/external.py"),
            ("PLATFORMIO_BUILD_FLAGS", "-DINJECTED=1"),
            ("PLATFORMIO_PACKAGES_DIR", "/tmp/shared-packages"),
            ("IDF_COMPONENT_REGISTRY_URL", "https://attacker.invalid"),
            ("IDF_COMPONENT_CONSTRAINTS", "attacker/component=*"),
            ("DEFAULT_COMPONENT_SERVICE_URL", "https://attacker.invalid"),
            ("IDF_TOOLS_PATH", "/tmp/shared-idf-tools"),
            ("CI_TESTING_IDF_VERSION", "4.4.0"),
            ("IDF_TARGET", "esp32"),
            ("SDKCONFIG_DEFAULTS", "/tmp/injected-sdkconfig"),
            ("CFLAGS", "-DINJECTED_BEHAVIOR=1"),
            ("CXXFLAGS", "-DINJECTED_BEHAVIOR=1"),
            ("CMAKE_TOOLCHAIN_FILE", "/tmp/injected-toolchain.cmake"),
            ("ICENAV3_LAT", "1.25"),
        ):
            with self.subTest(key=key), patch.dict(os.environ, {key: value}):
                with self.assertRaisesRegex(BuildError, key):
                    build_firmware(
                        self.project_dir,
                        self.environment,
                        runner=lambda command, cwd: self.fail(
                            "runner must not be called"
                        ),
                    )

    def test_build_uses_profile_private_platformio_stores(self):
        expected_root = (
            self.project_dir
            / ".pio/open-bike-build/platformio"
            / self.environment
        ).resolve()
        stale = expected_root / "packages" / "stale-unrecorded-core.txt"
        stale.parent.mkdir(parents=True)
        stale.write_text("must not seed the build\n")

        def runner(command, cwd):
            self.assertFalse(stale.exists())
            self.assertEqual(
                Path(os.environ["PLATFORMIO_PACKAGES_DIR"]),
                expected_root / "packages",
            )
            self.assertEqual(
                Path(os.environ["PLATFORMIO_CORE_DIR"]),
                expected_root,
            )
            self.assertEqual(
                Path(os.environ["PLATFORMIO_PLATFORMS_DIR"]),
                expected_root / "platforms",
            )
            self.assertEqual(
                Path(os.environ["PLATFORMIO_GLOBALLIB_DIR"]),
                expected_root / "lib",
            )
            self.assertEqual(
                Path(os.environ["PLATFORMIO_LIBDEPS_DIR"]),
                expected_root / "libdeps",
            )
            self.assertEqual(
                Path(os.environ["IDF_COMPONENT_CACHE_PATH"]),
                expected_root / "component-cache",
            )
            self.assertEqual(os.environ["IDF_COMPONENT_STRICT_CHECKSUM"], "1")
            self.assertEqual(os.environ["IDF_COMPONENT_VERIFY_SSL"], "1")
            self.assertEqual(os.environ["IDF_COMPONENT_CHECK_NEW_VERSION"], "0")
            nested_scons = json.loads(
                os.environ["OPEN_BIKE_PINNED_SCONS_PIOPM"]
            )
            expected_scons_url = next(
                url
                for name, url, _, _ in WAVESHARE_PLATFORM_PACKAGES
                if name == "tool-scons"
            )
            self.assertEqual(nested_scons["spec"]["owner"], "platformio")
            self.assertIsNone(nested_scons["spec"]["id"])
            self.assertEqual(nested_scons["spec"]["uri"], expected_scons_url)
            self.assertNotIn("PYTHONPATH", os.environ)
            self.assertEqual(
                Path(os.environ["IDF_TOOLS_PATH"]), expected_root
            )
            self.write_firmware()
            return subprocess.CompletedProcess(command, 0)

        build_firmware(self.project_dir, self.environment, runner=runner)

    def test_steady_build_discards_unattested_compiler_cache(self):
        expected_root = (
            self.project_dir
            / ".pio/open-bike-build/platformio"
            / self.environment
        ).resolve()
        stale_cache = expected_root / "build-cache" / "injected-object.o"
        stale_cache.parent.mkdir(parents=True)
        stale_cache.write_bytes(b"unattested compiler output")
        injected_global = expected_root / "lib/Injected/src/injected.cpp"
        injected_global.parent.mkdir(parents=True)
        injected_global.write_text("unattested source\n", encoding="utf-8")
        injected_board = expected_root / "boards/esp32-s3-devkitc-1.json"
        injected_board.parent.mkdir(parents=True)
        injected_board.write_text("{}\n", encoding="utf-8")
        retained_package = expected_root / "packages" / "retained-package.txt"
        retained_package.parent.mkdir(parents=True)
        retained_package.write_text("steady core state\n", encoding="utf-8")
        fake_manifest = (
            self.project_dir
            / ".pio/open-bike-build/builds"
            / self.environment
            / "current.json"
        )
        fake_manifest.parent.mkdir(parents=True)
        fake_manifest.write_text(
            json.dumps({"coreInputKey": "c" * 64}) + "\n",
            encoding="utf-8",
        )

        def runner(command, cwd):
            self.assertTrue(stale_cache.exists())
            self.assertFalse(injected_global.exists())
            self.assertFalse(injected_board.exists())
            self.assertTrue((expected_root / "build-cache").is_dir())
            selected_cache = Path(os.environ["PLATFORMIO_BUILD_CACHE_DIR"])
            self.assertTrue(selected_cache.is_relative_to(expected_root / "build-cache/application"))
            self.assertNotEqual(selected_cache, stale_cache.parent)
            self.assertTrue((expected_root / "lib").is_dir())
            self.assertTrue((expected_root / "boards").is_dir())
            self.assertTrue(retained_package.is_file())
            self.write_firmware()
            return subprocess.CompletedProcess(command, 0)

        with (
            patch(
                "build_firmware.prepare_generated_sdkconfigs",
                return_value=(self.project_dir / "sdkconfig.defaults",),
            ),
            patch("build_firmware.core_input_key", return_value="c" * 64),
            patch(
                "build_firmware.record_generated_sdkconfig_defaults",
                return_value=fake_manifest,
            ),
            patch("build_firmware.publish_shared_core", return_value="present"),
        ):
            build_firmware(self.project_dir, self.environment, runner=runner)

    def test_simulator_profile_is_attested_but_cannot_upload(self):
        output = StringIO()
        with redirect_stdout(output):
            _print_provenance(
                "FIRMWARE_BUILD_PROVENANCE",
                SIMULATOR_ENVIRONMENT,
                "a" * 40,
                {"uploadEligible": False},
            )
        self.assertIn("uploadEligible=0", output.getvalue())
        with self.assertRaisesRegex(BuildError, "simulator profile is build-only"):
            upload_firmware(self.project_dir, SIMULATOR_ENVIRONMENT, "/dev/test")

    def test_provenance_emits_canonical_core_attestation_digest(self):
        output = StringIO()
        digest = "c" * 64
        with redirect_stdout(output):
            _print_provenance(
                "FIRMWARE_BUILD_PROVENANCE",
                self.environment,
                "a" * 40,
                {"coreAttestationSha256": digest},
            )

        self.assertIn(f"coreAttestationSha256={digest}", output.getvalue())
        self.assertIn("FIRMWARE_BUILD_PROVENANCE schema=2", output.getvalue())
        fields = {
            item.split("=", 1)[0]
            for item in output.getvalue().strip().split()[1:]
        }
        self.assertEqual(
            {
                "schema",
                "environment",
                "git",
                "uploadEligible",
                "coreCache",
                "coreInputKey",
                "runtimeLockSetId",
                "runtimeManifestSha256",
                "runtimeTarget",
                "runtimeBundleSha256",
                "runtimeTreeSha256",
                "runtimePythonSha256",
                "runtimePioSha256",
                "runtimeUvSha256",
                "runtimePythonVersion",
                "runtimePlatformioVersion",
                "runtimeTopLevelDistributionsSha256",
                "runtimePioarduinoRootDistributionsSha256",
                "runtimeEspIdfDistributionsSha256",
                "runtimeUvDistributionsSha256",
                "runtimeEsptoolDistributionsSha256",
                "runtimeBootstrapMs",
                "runtimeSharedMs",
                "runtimeHydrationMs",
                "runtimeVerificationMs",
                "runtimePioarduinoPenvTreeSha256",
                "runtimeEspIdfVenvTreeSha256",
                "runtimeTransformedPlatformTreeSha256",
                "phasePlatformPreparationMs",
                "phaseCustomCoreBootstrapMs",
                "phaseApplicationCompileMs",
                "phaseApplicationBuildMs",
                "phaseLinkMs",
                "phaseAttestationMs",
                "phaseTotalMs",
                "sourceDateEpoch",
                "buildTimestamp",
                "firmwareBinSha256",
                "firmwareElfSha256",
                "bootloaderBinSha256",
                "partitionTableBinSha256",
                "bootApp0Sha256",
                "flashPlanSha256",
                "coreAttestationSha256",
                "platformArchiveSha256",
                "platformPackagesSha256",
                "libraryDependenciesSha256",
                "managedComponentsSha256",
            },
            fields,
        )

    def test_verified_config_preserves_local_file_paths_through_ini_interpolation(self):
        self.platform_config_patch.stop()
        try:
            with tempfile.TemporaryDirectory() as directory:
                project = Path(directory).resolve() / "consumer with 100% space's#tag"
                project.mkdir()
                (project / "platformio.ini").write_text(
                    f"[env:{self.environment}]\nplatform = {WAVESHARE_PLATFORM_URL}\n"
                )
                staged = project / ".pio/staged platform"
                with (
                    patch("build_firmware._stage_verified_platform", return_value=staged),
                    patch("build_firmware._download_verified_archive", side_effect=lambda downloads, **kwargs: downloads / kwargs["filename"]),
                    patch("build_firmware.WAVESHARE_PLATFORM_PACKAGES", (("tool-test", "https://example.invalid/tool.zip", "a" * 64, 1),)),
                ):
                    config, _ = _verified_platformio_project_config(project)
                for name in ("platformio-verified.ini", "platformio-bootstrap.ini", "platformio-custom-core.ini"):
                    parser = configparser.ConfigParser(inline_comment_prefixes=("#", ";"))
                    parser.read(config.with_name(name))
                    section = parser[f"env:{self.environment}"]
                    self.assertEqual(section["platform"], "file://" + str(staged))
                    expected = project / ".pio/open-bike-build/downloads/platform-packages" / ("tool-test-" + "a" * 64 + ".zip")
                    self.assertEqual(section["platform_packages"].strip(), "tool-test @ file://" + str(expected))
        finally:
            self.platform_config_patch.start()

    def test_downloads_and_content_pins_platform_project_config(self):
        self.platform_config_patch.stop()
        payload = platform_archive_bytes()
        expected_sha = hashlib.sha256(payload).hexdigest()
        package_payload = b"trusted package archive"
        package_sha = hashlib.sha256(package_payload).hexdigest()
        package_url = "https://example.invalid/tool.zip"
        (self.project_dir / "platformio.ini").write_text(
            f"[env:{self.environment}]\nplatform = {WAVESHARE_PLATFORM_URL}\n",
            encoding="utf-8",
        )
        with (
            patch.dict(
                os.environ,
                {"OPEN_BIKE_FIRMWARE_RUNTIME_PROVENANCE": runtime_provenance_for_platform(expected_sha)},
            ),
            patch(
                "build_firmware.WAVESHARE_PLATFORM_ARCHIVE_SHA256",
                expected_sha,
            ),
            patch(
                "build_firmware.WAVESHARE_PLATFORM_ARCHIVE_SIZE",
                len(payload),
            ),
            patch(
                "build_firmware.WAVESHARE_PLATFORM_PACKAGES",
                (("tool-test", package_url, package_sha, len(package_payload)),),
            ),
            patch(
                "build_firmware.urllib.request.urlopen",
                side_effect=lambda url, timeout: io.BytesIO(
                    payload if url == WAVESHARE_PLATFORM_URL else package_payload
                ),
            ) as download,
        ):
            config, archive = _verified_platformio_project_config(
                self.project_dir
            )
            self.assertEqual(archive.read_bytes(), payload)
            verified = config.read_text(encoding="utf-8")
            self.assertIn("platform-staging", verified)
            self.assertIn("tool-test @ file://", verified)
            self.assertNotIn(WAVESHARE_PLATFORM_URL, verified)
            _verified_platformio_project_config(self.project_dir)
            self.assertEqual(download.call_count, 2)
            staging_parent = (
                self.project_dir
                / ".pio/open-bike-build/platform-staging"
                / expected_sha
            )
            staged_platform = next(staging_parent.iterdir())
            platform_json = staged_platform / "platform.json"
            self.assertEqual(staged_platform.stat().st_mode & 0o777, 0o755)
            self.assertEqual(platform_json.stat().st_mode & 0o777, 0o444)
            self.assertTrue(
                all(
                    path.stat().st_mode & 0o777 == 0o755
                    for path in staged_platform.rglob("*")
                    if path.is_dir()
                )
            )
            platform_json.chmod(0o644)
            with self.assertRaisesRegex(BuildError, "permissions changed"):
                _verified_platformio_project_config(self.project_dir)
        self.platform_config_patch.start()

    def test_platform_staging_identity_includes_transform_source(self):
        self.platform_config_patch.stop()
        payload = platform_archive_bytes()
        expected_sha = hashlib.sha256(payload).hexdigest()
        package_payload = b"trusted package archive"
        package_sha = hashlib.sha256(package_payload).hexdigest()
        package_url = "https://example.invalid/tool.zip"
        (self.project_dir / "platformio.ini").write_text(
            f"[env:{self.environment}]\nplatform = {WAVESHARE_PLATFORM_URL}\n",
            encoding="utf-8",
        )
        try:
            with (
                patch.dict(
                    os.environ,
                    {
                        "OPEN_BIKE_FIRMWARE_RUNTIME_PROVENANCE": (
                            runtime_provenance_for_platform(expected_sha)
                        )
                    },
                ),
                patch(
                    "build_firmware.WAVESHARE_PLATFORM_ARCHIVE_SHA256",
                    expected_sha,
                ),
                patch(
                    "build_firmware.WAVESHARE_PLATFORM_ARCHIVE_SIZE",
                    len(payload),
                ),
                patch(
                    "build_firmware.WAVESHARE_PLATFORM_PACKAGES",
                    (("tool-test", package_url, package_sha, len(package_payload)),),
                ),
                patch(
                    "build_firmware.urllib.request.urlopen",
                    side_effect=lambda url, timeout: io.BytesIO(
                        payload if url == WAVESHARE_PLATFORM_URL else package_payload
                    ),
                ),
                patch(
                    "build_firmware.pioarduino_transform_source_sha256",
                    side_effect=("a" * 64, "b" * 64),
                ),
            ):
                first, _ = _verified_platformio_project_config(self.project_dir)
                first_text = first.read_text(encoding="utf-8")
                second, _ = _verified_platformio_project_config(self.project_dir)
        finally:
            self.platform_config_patch.start()

        self.assertNotEqual(
            first_text,
            second.read_text(encoding="utf-8"),
        )

    def test_bootstrap_wrappers_are_absent_from_steady_build_config(self):
        self.platform_config_patch.stop()
        payload = platform_archive_bytes()
        expected_sha = hashlib.sha256(payload).hexdigest()
        package_payload = b"trusted wrapper archive"
        package_sha = hashlib.sha256(package_payload).hexdigest()
        package_url = "https://example.invalid/toolchain.zip"
        scons_payload = b"trusted scons archive"
        scons_sha = hashlib.sha256(scons_payload).hexdigest()
        scons_url = "https://example.invalid/scons.tar.gz"
        (self.project_dir / "platformio.ini").write_text(
            f"[env:{self.environment}]\nplatform = {WAVESHARE_PLATFORM_URL}\n",
            encoding="utf-8",
        )
        with (
            patch.dict(
                os.environ,
                {"OPEN_BIKE_FIRMWARE_RUNTIME_PROVENANCE": runtime_provenance_for_platform(expected_sha)},
            ),
            patch("build_firmware.WAVESHARE_PLATFORM_ARCHIVE_SHA256", expected_sha),
            patch("build_firmware.WAVESHARE_PLATFORM_ARCHIVE_SIZE", len(payload)),
            patch(
                "build_firmware.WAVESHARE_PLATFORM_PACKAGES",
                (
                    (
                        "toolchain-xtensa-esp-elf",
                        package_url,
                        package_sha,
                        len(package_payload),
                    ),
                    (
                        "tool-scons",
                        scons_url,
                        scons_sha,
                        len(scons_payload),
                    ),
                ),
            ),
            patch(
                "build_firmware.urllib.request.urlopen",
                side_effect=lambda url, timeout: io.BytesIO({
                    WAVESHARE_PLATFORM_URL: payload,
                    package_url: package_payload,
                    scons_url: scons_payload,
                }[url]),
            ),
        ):
            steady, _ = _verified_platformio_project_config(self.project_dir)
        bootstrap = steady.with_name("platformio-bootstrap.ini")
        custom_core = steady.with_name("platformio-custom-core.ini")
        self.assertNotIn(
            "toolchain-xtensa-esp-elf @ file://",
            steady.read_text(encoding="utf-8"),
        )
        self.assertIn(
            "toolchain-xtensa-esp-elf @ file://",
            bootstrap.read_text(encoding="utf-8"),
        )
        self.assertNotIn(
            "tool-scons @ file://",
            steady.read_text(encoding="utf-8"),
        )
        self.assertNotIn(
            "tool-scons @ file://",
            bootstrap.read_text(encoding="utf-8"),
        )
        self.assertNotIn(
            "toolchain-xtensa-esp-elf @ file://",
            custom_core.read_text(encoding="utf-8"),
        )
        self.platform_config_patch.start()

    def test_platformio_core_scons_is_seeded_from_pinned_archive(self):
        self.scons_seed_patch.stop()
        archive = self.project_dir / "scons.tar.gz"
        source = self.project_dir / "scons-source"
        runtime = source / "scons-local-4.8.1/SCons/Script/__init__.py"
        runtime.parent.mkdir(parents=True)
        runtime.write_text("# pinned runtime\n", encoding="utf-8")
        (source / "package.json").write_text(
            '{"name":"tool-scons","version":"4.40801.0"}\n',
            encoding="utf-8",
        )
        with tarfile.open(archive, mode="w:gz") as bundle:
            bundle.add(source / "package.json", arcname="package.json")
            bundle.add(
                source / "scons-local-4.8.1",
                arcname="scons-local-4.8.1",
            )

        (
            self.project_dir
            / ".pio/open-bike-build/platformio"
            / self.environment
            / "packages"
        ).mkdir(parents=True)

        _seed_pinned_scons_package(
            self.project_dir, self.environment, archive
        )

        package = (
            self.project_dir
            / ".pio/open-bike-build/platformio"
            / self.environment
            / "packages/tool-scons"
        )
        self.assertEqual((package / "package.json").read_text(encoding="utf-8"),
                         '{"name":"tool-scons","version":"4.40801.0"}\n')
        marker = json.loads((package / ".piopm").read_text(encoding="utf-8"))
        self.assertEqual(marker["spec"]["owner"], "platformio")
        self.assertEqual(marker["spec"]["id"], 8192)
        self.assertEqual(marker["spec"]["name"], "tool-scons")
        self.assertIsNone(marker["spec"]["uri"])
        self.scons_seed_patch.start()

    def test_rejects_platform_download_with_wrong_content_digest(self):
        self.platform_config_patch.stop()
        (self.project_dir / "platformio.ini").write_text(
            f"[env:{self.environment}]\nplatform = {WAVESHARE_PLATFORM_URL}\n",
            encoding="utf-8",
        )
        replaced = b"replaced release asset"
        with (
            patch(
                "build_firmware.WAVESHARE_PLATFORM_ARCHIVE_SIZE",
                len(replaced),
            ),
            patch("build_firmware.WAVESHARE_PLATFORM_PACKAGES", ()),
            patch(
                "build_firmware.urllib.request.urlopen",
                return_value=io.BytesIO(replaced),
            ),
        ):
            with self.assertRaisesRegex(BuildError, "does not match"):
                _verified_platformio_project_config(self.project_dir)
        self.platform_config_patch.start()

    def test_scrubs_unrecognized_ambient_values_from_platformio(self):
        sentinel = "OPEN_BIKE_UNTRACKED_INPUT"

        def runner(command, cwd):
            self.assertNotIn(sentinel, os.environ)
            self.write_firmware()
            return subprocess.CompletedProcess(command, 0)

        with patch.dict(os.environ, {sentinel: "must-not-cross"}):
            build_firmware(self.project_dir, self.environment, runner=runner)
            self.assertEqual(os.environ[sentinel], "must-not-cross")

    def test_upload_rejects_non_amoled_profiles(self):
        with (self.project_dir / "platformio.ini").open("a", encoding="utf-8") as stream:
            stream.write("[env:WAVESHARE_TEST]\nplatform = test\n")
        with self.assertRaisesRegex(BuildError, "limited to attested"):
            upload_firmware(
                self.project_dir,
                "WAVESHARE_TEST",
                "/dev/cu.test",
                runner=lambda command, cwd: self.fail("runner must not be called"),
            )

    def test_project_wide_lock_serializes_every_profile(self):
        lock = (
            self.project_dir
            / ".pio/open-bike-build/locks/deterministic-build.lock"
        )
        lock.mkdir(parents=True)
        for environment in (self.environment, self.other_environment):
            with self.subTest(environment=environment):
                with self.assertRaisesRegex(BuildError, "project lock"):
                    build_firmware(
                        self.project_dir,
                        environment,
                        runner=lambda command, cwd: self.fail(
                            "runner must not be called"
                        ),
                    )

    def test_source_change_during_build_is_rejected(self):
        def runner(command, cwd):
            (self.project_dir / "platformio.ini").write_text(
                f"[env:{self.environment}]\nplatform = changed\n",
                encoding="utf-8",
            )
            self.write_firmware()
            return subprocess.CompletedProcess(command, 0)

        with self.assertRaisesRegex(BuildError, "identity changed during"):
            build_firmware(self.project_dir, self.environment, runner=runner)

    def test_unrecorded_managed_components_are_removed_before_build(self):
        component = self.project_dir / "managed_components/vendor__component"
        component.mkdir(parents=True)
        (component / ".component_hash").write_text("stale registry hash\n")
        (component / "component.cpp").write_text("injected source\n")

        def runner(command, cwd):
            self.assertFalse((self.project_dir / "managed_components").exists())
            self.write_firmware()
            return subprocess.CompletedProcess(command, 0)

        build_firmware(self.project_dir, self.environment, runner=runner)

    def test_dirty_source_cannot_cross_upload_boundary(self):
        self.write_firmware()
        (self.project_dir / "platformio.ini").write_text(
            f"[env:{self.environment}]\nplatform = dirty\n",
            encoding="utf-8",
        )
        with self.assertRaisesRegex(BuildError, "exact clean Git"):
            upload_firmware(
                self.project_dir,
                self.environment,
                "/dev/cu.test",
                runner=lambda command, cwd: self.fail("runner must not be called"),
            )


class NoExceptionLibraryObjectTests(unittest.TestCase):
    def test_build_fails_when_gfx_objects_keep_exception_tables(self):
        with tempfile.TemporaryDirectory() as directory:
            project = Path(directory).resolve()
            environment = "WAVESHARE_AMOLED_175_PRODUCTION"
            gfx = project / ".pio/build" / environment / "lib306/GFX Library for Arduino"
            with self.assertRaisesRegex(BuildError, "no-exception library verification failed: no objects"):
                _require_no_exception_library_objects(project, environment)
            write_elf_object(gfx / "Arduino_GFX.cpp.o", (".text", ".literal"))
            output = StringIO()
            with redirect_stdout(output):
                _require_no_exception_library_objects(project, environment)
            self.assertIn(f"FIRMWARE_NO_EXCEPTION_OBJECTS schema=1 environment={environment} objects=1", output.getvalue())
            write_elf_object(gfx / "Arduino_G.cpp.o", (".text", ".eh_frame"))
            with self.assertRaisesRegex(BuildError, r"exception tables: lib306/GFX Library for Arduino/Arduino_G\.cpp\.o"):
                _require_no_exception_library_objects(project, environment)

    def test_build_fails_when_the_stack_protector_leaves_its_scope(self):
        with tempfile.TemporaryDirectory() as directory:
            project = Path(directory).resolve()
            environment = "WAVESHARE_AMOLED_175_PRODUCTION"
            build_dir = project / ".pio/build" / environment
            with self.assertRaisesRegex(BuildError, "stack protector scope verification failed: protected libraries without any built object"):
                _require_stack_protector_scope(project, environment)
            for library in STACK_PROTECTED_LIBRARIES:
                write_elf_object(build_dir / f"lib0a1/{library}/{library}.cpp.o", (".text",), ("__stack_chk_fail",))
            write_elf_object(build_dir / "src/main.cpp.o", (".text",))
            output = StringIO()
            with redirect_stdout(output):
                _require_stack_protector_scope(project, environment)
            self.assertIn(
                f"FIRMWARE_STACK_PROTECTOR_SCOPE schema=1 environment={environment} "
                f"protectedLibraries={len(STACK_PROTECTED_LIBRARIES)} protectedObjects={len(STACK_PROTECTED_LIBRARIES)} "
                f"guardedObjects={len(STACK_PROTECTED_LIBRARIES)} unprotectedObjects=1",
                output.getvalue(),
            )
            write_elf_object(build_dir / "src/main.cpp.o", (".text",), ("__stack_chk_guard",))
            with self.assertRaisesRegex(BuildError, r"still use the stack protector: src/main\.cpp\.o"):
                _require_stack_protector_scope(project, environment)

    def test_receiver_board_build_requires_the_guarded_gnss_parser(self):
        with tempfile.TemporaryDirectory() as directory:
            project = Path(directory).resolve()
            environment = "WAVESHARE_AMOLED_175_GNSS_PRODUCTION"
            build_dir = project / ".pio/build" / environment
            for library in STACK_PROTECTED_LIBRARIES:
                write_elf_object(build_dir / f"lib0a1/{library}/{library}.cpp.o", (".text",), ("__stack_chk_fail",))
            with self.assertRaisesRegex(BuildError, "protected libraries without any built object: NeoGPS, position_source"):
                _require_stack_protector_scope(project, environment)
            write_elf_object(build_dir / "lib689/NeoGPS/NMEAGPS.cpp.o", (".text",), ("__stack_chk_fail",))
            write_elf_object(build_dir / "libcf6/position_source/gnss_receiver.cpp.o", (".text",), ("__stack_chk_guard",))
            output = StringIO()
            with redirect_stdout(output):
                _require_stack_protector_scope(project, environment)
            self.assertIn(f"protectedLibraries={len(STACK_PROTECTED_LIBRARIES) + 2} ", output.getvalue())
            self.assertIn("guardedByLibrary=NeoGPS:1/1,", output.getvalue())
            self.assertIn(",position_source:1/1", output.getvalue())


class SharedCoreTransportRecordTests(unittest.TestCase):
    def test_build_manifest_records_the_shared_core_transport_status(self):
        with tempfile.TemporaryDirectory() as directory:
            manifest_path = Path(directory) / "current.json"
            manifest_path.write_text(json.dumps({"schema": 1}), encoding="utf-8")

            recorded = _record_build_phase_timings(
                manifest_path, {"total": 1}, "skipped"
            )

            self.assertEqual(recorded["sharedCoreTransport"], "skipped")
            self.assertEqual(recorded["phaseTimingsMs"], {"total": 1})
            stored = json.loads(manifest_path.read_text(encoding="utf-8"))
            self.assertEqual(stored["sharedCoreTransport"], "skipped")

    def test_every_publisher_outcome_is_recordable(self):
        with tempfile.TemporaryDirectory() as directory:
            manifest_path = Path(directory) / "current.json"
            for status in ("ineligible", "present", "published", "skipped"):
                manifest_path.write_text(json.dumps({"schema": 1}), encoding="utf-8")

                recorded = _record_build_phase_timings(manifest_path, {"total": 1}, status)

                self.assertEqual(recorded["sharedCoreTransport"], status)

    def test_unknown_shared_core_transport_status_fails_closed(self):
        with tempfile.TemporaryDirectory() as directory:
            manifest_path = Path(directory) / "current.json"
            manifest_path.write_text(json.dumps({"schema": 1}), encoding="utf-8")

            for status in ("unknown", None, ""):
                with self.assertRaisesRegex(BuildError, "shared core transport status is invalid"):
                    _record_build_phase_timings(manifest_path, {"total": 1}, status)

            self.assertEqual(
                json.loads(manifest_path.read_text(encoding="utf-8")), {"schema": 1}
            )

if __name__ == "__main__":
    unittest.main()

