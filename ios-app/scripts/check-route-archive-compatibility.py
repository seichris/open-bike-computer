#!/usr/bin/env python3
"""Route archives across app versions: an earlier commit's readers against
this tree's writers, and the other way round.

Builds ios-app/tests/route-archive-compatibility/main.swift twice, against
the commit pinned by protocol/fixtures/route-archive-v1/SOURCE (read with
`git archive`) and against this working tree, using each tree's own
`saved-route-detour-acceptance` source list. Each build writes the archives
its version makes from the same inputs (an imported GPX route and a saved
route-service route), then each build decodes all of them: old->old,
old->new, new->old and new->new. Every archive must pass the decoder's
integrity check unchanged.

By default both writers must reproduce the checked-in archives. With
`--update-fixtures` only new-*.json is refreshed, and only after both
readers pass and main-*.json matches the pinned writer. With a different
`--ref` or an explicit `--new-ref` the comparison is read-only and
independent of the fixture bytes.
"""
from __future__ import annotations

import argparse
import io
import json
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
DRIVER = REPO / "ios-app/tests/route-archive-compatibility/main.swift"
FIXTURES = REPO / "protocol/fixtures/route-archive-v1"
DETOUR_FIXTURES = REPO / "protocol/fixtures/bicycle-detour-v1"
GROUP = "saved-route-detour-acceptance"
ARCHIVES = ("imported-gpx.json", "saved-route.json")


def group_sources(root: Path) -> list[Path]:
    groups = json.loads((root / "tools/development/swift-sources.json").read_text())["groups"]

    def expand(name: str) -> list[str]:
        group = groups[name]
        out: list[str] = []
        for child in group.get("groups", []):
            out += expand(child)
        return out + group.get("sources", [])

    sources = [root / path for path in expand(GROUP) if not path.endswith("/main.swift")]
    return list(dict.fromkeys(sources))


def build(root: Path, output: Path) -> Path:
    binary = output / "route-archive-compatibility"
    flags = ["-swift-version", "6", "-default-isolation", "MainActor", "-o", str(binary)]
    if root == REPO:
        command = [sys.executable, str(REPO / "tools/development/swift_compile.py"),
                   "route-archive-compatibility", "--", *flags, "-warnings-as-errors"]
    else:
        command = ["xcrun", "swiftc", *flags, *map(str, group_sources(root)), str(DRIVER)]
    subprocess.run(command, check=True, cwd=root)
    return binary


def pinned_source() -> str:
    match = re.fullmatch(r"main-\*\.json written by ([0-9a-f]{40})\n?", (FIXTURES / "SOURCE").read_text())
    if not match:
        raise ValueError("expected the original writer's full commit ID in route-archive-v1/SOURCE")
    return match[1]


def resolve(ref: str, *, fetch_pinned: bool = False) -> str:
    command = ["git", "rev-parse", "--verify", "--end-of-options", ref + "^{commit}"]
    result = subprocess.run(command, cwd=REPO, capture_output=True, text=True)
    if result.returncode and fetch_pinned and ref == pinned_source():
        # A shallow Actions checkout has the merge tree but may lack this
        # exact earlier writer. Never follow a moving branch or fetch a CLI ref.
        subprocess.run(["git", "fetch", "--no-tags", "--no-write-fetch-head", "--depth=1", "origin", ref],
                       cwd=REPO, check=True)
        result = subprocess.run(command, cwd=REPO, capture_output=True, text=True)
    if result.returncode:
        raise ValueError(f"missing route reader commit {ref}. Use --fetch-pinned for a shallow checkout")
    return result.stdout.strip()


def extract(sha: str, destination: Path) -> None:
    archive = subprocess.run(["git", "archive", sha, "ios-app/BikeComputer", "tools/development"],
                             check=True, cwd=REPO, capture_output=True).stdout
    with tarfile.open(fileobj=io.BytesIO(archive)) as tar:
        tar.extractall(destination, filter="data")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--ref", help="earlier reader to compare (default is the pinned SOURCE commit)")
    parser.add_argument("--new-ref", help="build the new side from this commit instead of the working tree")
    parser.add_argument("--update-fixtures", action="store_true", help="refresh new-*.json only")
    parser.add_argument("--fetch-pinned", action="store_true", help="fetch the SOURCE commit if missing")
    args = parser.parse_args()
    try:
        pinned = pinned_source()
        sha = resolve(args.ref or pinned, fetch_pinned=args.fetch_pinned)
        new_sha = resolve(args.new_ref) if args.new_ref else None
    except (OSError, ValueError) as error:
        parser.error(str(error))
    custom = sha != pinned or new_sha is not None
    if custom and args.update_fixtures:
        parser.error("--update-fixtures requires the pinned reader and the working tree")

    with tempfile.TemporaryDirectory(prefix="route-archive-compat-") as scratch:
        scratch_path = Path(scratch)
        old_root = scratch_path / "old"
        old_root.mkdir()
        extract(sha, old_root)
        new_root = REPO
        if new_sha:
            new_root = scratch_path / "new"
            new_root.mkdir()
            extract(new_sha, new_root)
        made: dict[str, Path] = {}
        binaries: dict[str, Path] = {}
        for name, root in (("main", old_root), ("new", new_root)):
            out = scratch_path / f"{name}-build"
            out.mkdir()
            binaries[name] = build(root, out)
            made[name] = scratch_path / f"{name}-archives"
            made[name].mkdir()
            subprocess.run([str(binaries[name]), "make", str(DETOUR_FIXTURES), str(made[name])], check=True)

        failures = 0
        files = [made[writer] / archive for writer in ("main", "new") for archive in ARCHIVES]
        for reader in ("main", "new"):
            print(f"== {reader} reader ({sha[:12] if reader == 'main' else new_sha or 'this tree'})", flush=True)
            if subprocess.run([str(binaries[reader]), "check", *map(str, files)]).returncode != 0:
                failures += 1

        if custom:
            print("Custom reader comparison. Checked-in fixtures were not compared or updated.")
        else:
            writers = ("main",) if args.update_fixtures else ("main", "new")
            for writer in writers:
                for archive in ARCHIVES:
                    fixture = FIXTURES / f"{writer}-{archive}"
                    if not fixture.exists() or fixture.read_bytes() != (made[writer] / archive).read_bytes():
                        print(f"FAIL {fixture.relative_to(REPO)} differs from what {writer} writes")
                        failures += 1
            if args.update_fixtures and not failures:
                for archive in ARCHIVES:
                    shutil.copyfile(made["new"] / archive, FIXTURES / f"new-{archive}")
        print("route archive compatibility:", "FAILED" if failures else "passed")
        return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
