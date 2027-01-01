#!/usr/bin/env python3
"""Qualify core relocation and library reuse with real, build-only worktrees."""

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path


IMAGE_FIELDS = (
    "firmwareBinSha256", "bootloaderBinSha256", "partitionTableBinSha256", "bootApp0Sha256",
)


def _run(command, *, cwd=None, env=None):
    return subprocess.run(command, cwd=cwd, env=env, check=True, capture_output=True, text=True).stdout.strip()


def _writable_tree(root):
    if root.is_symlink() or not root.is_dir():
        raise RuntimeError("unsafe benchmark cleanup directory")
    root.chmod(0o700)
    for directory, dirs, files in os.walk(root, followlinks=False):
        for name in dirs:
            path = Path(directory) / name
            if not path.is_symlink():
                path.chmod(path.stat().st_mode | 0o700)
        for name in files:
            path = Path(directory) / name
            if not path.is_symlink():
                path.chmod(path.stat().st_mode | 0o600)


def _check_ci_restore(cold, record, *, mode, objects):
    if (record["coreCache"] != "hit" or record["sharedRestoreMs"] is None
            or record["phaseTimingsMs"]["customCoreBootstrap"] != 0
            or not record["verifiedCopy"] or record["prepareMode"] != mode
            or bool(record["cacheObjectHits"]) != objects):
        raise RuntimeError("CI comparison did not exercise the requested cache path")
    for field in ("git", "coreInputKey", *IMAGE_FIELDS, "firmwareElfSha256", "flashPlanSha256"):
        if not cold[field] or record[field] != cold[field]:
            raise RuntimeError(f"CI restore changed {field}")


def benchmark(repo, environment, output, *, compare_ci=False):
    revision = _run(["git", "rev-parse", "HEAD"], cwd=repo)
    output = output.resolve()
    output.parent.mkdir(parents=True, exist_ok=True)
    sandbox = Path(tempfile.mkdtemp(prefix="firmware-cache-qualification-")).resolve()
    cache_environment = {**os.environ, "OPEN_BIKE_FIRMWARE_BUILD_CACHE": str(sandbox / "transport")}
    cache_environment.pop("LD_LIBRARY_PATH", None)
    cache_environment.pop("OPEN_BIKE_FIRMWARE_EPHEMERAL", None)
    cache_environment.pop("OPEN_BIKE_FIRMWARE_QUALIFICATION", None)
    if compare_ci:
        cache_environment["OPEN_BIKE_FIRMWARE_EPHEMERAL"] = "1"
        cache_environment["OPEN_BIKE_FIRMWARE_QUALIFICATION"] = "fresh"
    active = []
    results = {}

    def add(name, ref):
        checkout = sandbox / name
        _run(["git", "worktree", "add", "--detach", str(checkout), ref], cwd=repo)
        active.append(checkout)
        return checkout

    def remove(checkout):
        _writable_tree(checkout)
        _run(["git", "worktree", "remove", "--force", str(checkout)], cwd=repo)
        active.remove(checkout)

    def build(checkout, phase):
        print(f"Firmware cache qualification: {phase}", flush=True)
        started = time.monotonic()
        log = output.parent / f"{output.stem}-{phase}.log"
        with log.open("w") as stream:
            result = subprocess.run(
                [sys.executable, "tools/build_firmware.py", environment],
                cwd=checkout / "esp32", env=cache_environment,
                stdout=stream, stderr=subprocess.STDOUT,
            )
        if result.returncode:
            raise RuntimeError(f"{phase} build failed; inspect {log}")
        manifest_path = checkout / "esp32/.pio/open-bike-build/builds" / environment / "current.json"
        manifest = json.loads(manifest_path.read_text())
        contents = log.read_text()
        if not (checkout / "esp32/.pio/build" / environment / "firmware.map").is_file():
            raise RuntimeError(f"{phase} did not generate linker evidence")
        restore = re.search(r"FIRMWARE_SHARED_CORE_CACHE .*status=hit .*restoreMs=(\d+)", contents)
        prepare = re.search(r"FIRMWARE_CORE_PREPARE mode=(\w+) elapsedMs=(\d+)", contents)
        extraction = re.search(r"FIRMWARE_CORE_EXTRACTION mode=(\w+)", contents)
        merges = re.search(r"FIRMWARE_INCLUDE_MERGES calls=(\d+)", contents)
        if compare_ci and re.search(r"Retrieved .*\.(?:bin|elf)' from cache", contents):
            raise RuntimeError(f"{phase} restored a final image during qualification")
        record = {
            "extraction": extraction[1] if extraction else None,
            "includeMerges": int(merges[1]) if merges else 0,
            "prepareMode": prepare[1] if prepare else None,
            "prepareMs": int(prepare[2]) if prepare else None,
            "sharedRestoreMs": int(restore[1]) if restore else None,
            "verifiedCopy": "FIRMWARE_CORE_IMPORT mode=verified-copy " in contents,
            "wallMs": round((time.monotonic() - started) * 1000),
            "git": _run(["git", "rev-parse", "HEAD"], cwd=checkout),
            "coreCache": manifest["coreCache"], "coreInputKey": manifest["coreInputKey"],
            "phaseTimingsMs": manifest["phaseTimingsMs"],
            "cacheObjectHits": len(re.findall(r"Retrieved .*\.o' from cache", contents)),
            "firmwareElfSha256": manifest["firmwareElfSha256"],
            "flashPlanSha256": manifest["flashPlanSha256"],
            **{key: manifest[key] for key in IMAGE_FIELDS},
        }
        print(phase, json.dumps(record), flush=True)
        results[phase] = record
        output.write_text(json.dumps({"schema": 1, "environment": environment, "revision": revision, "builds": results}, indent=2) + "\n")
        return record

    try:
        producer = add("producer", revision)
        cold = build(producer, "cold")
        if compare_ci:
            # Git, path, runtime, downloads and transport stay fixed. Recreate
            # the checkout so no active SDK or private core survives a phase.
            remove(producer)
            saved = sandbox / "objects"
            # Compare each change against the same seed. Alternate order to
            # spread runner drift across the two board families.
            variants = ["baseline", "archive", "scons", "optimized"]
            if "206" in environment:
                variants.reverse()
            phases = ["seed", *variants]
            if environment == "WAVESHARE_AMOLED_175":
                phases.extend(["repeat", "sample"])
            for phase in phases:
                objects = phase != "seed"
                cache_environment["OPEN_BIKE_FIRMWARE_QUALIFICATION"] = phase
                checkout = add("producer", revision)
                application = checkout / "esp32/.pio/open-bike-build/platformio" / environment / "build-cache/application"
                if objects:
                    shutil.copytree(saved, application)
                record = build(checkout, phase)
                _check_ci_restore(cold, record, mode="repeat" if phase == "repeat" else "verified", objects=objects)
                combined = phase in {"seed", "archive", "optimized", "sample"}
                if record["extraction"] != ("combined" if combined else "separate"):
                    raise RuntimeError(f"{phase} used the wrong extraction path")
                if bool(record["includeMerges"]) != (phase in {"seed", "scons", "optimized", "sample"}):
                    raise RuntimeError(f"{phase} used the wrong include path merge")
                if phase == "seed":
                    application.rename(saved)
                remove(checkout)
            print("Verified identical CI firmware, ELF and flash plan", flush=True)
            return results
        warm = build(producer, "warm")
        if warm["coreCache"] != "hit" or any(cold[key] != warm[key] for key in (*IMAGE_FIELDS, "firmwareElfSha256", "flashPlanSha256")):
            raise RuntimeError("same-head warm rebuild changed its artifacts")
        source = producer / "esp32/lib/firmware_metadata/firmware_metadata.cpp"
        with source.open("a") as stream:
            stream.write("\n// Source-only cache qualification commit.\n")
        _run(["git", "add", str(source)], cwd=producer)
        _run(["git", "-c", "user.name=Firmware cache qualification", "-c", "user.email=cache@example.invalid", "commit", "--no-gpg-sign", "-m", "Qualify source-only compilation reuse"], cwd=producer)
        changed = build(producer, "source-only")
        if changed["coreCache"] != "hit" or changed["coreInputKey"] != cold["coreInputKey"] or changed["cacheObjectHits"] == 0:
            raise RuntimeError("source-only commit did not reuse core and object caches")
        # Bound peak disk use; the next build must work after the producer vanishes.
        remove(producer)
        consumer = add("consumer with a longer path", revision)
        relocated = build(consumer, "new-worktree")
        if relocated["coreCache"] != "hit" or relocated["phaseTimingsMs"]["customCoreBootstrap"] != 0 or any(cold[key] != relocated[key] for key in IMAGE_FIELDS):
            raise RuntimeError("cross-worktree core restore changed the firmware images")
        print(f"Firmware cache qualification passed: {output}", flush=True)
    finally:
        for checkout in list(active):
            remove(checkout)
        _writable_tree(sandbox)
        shutil.rmtree(sandbox)
    return results


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    sys.path.insert(0, str(Path(__file__).resolve().parents[2] / ".github/scripts"))
    from changed_components import select_firmware_targets

    parser.add_argument("environment", choices=select_firmware_targets("all"))
    parser.add_argument("--compare-ci", action="store_true", help="compare fresh CI restores at one path")
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    benchmark(Path(__file__).resolve().parents[2], args.environment, args.output, compare_ci=args.compare_ci)
