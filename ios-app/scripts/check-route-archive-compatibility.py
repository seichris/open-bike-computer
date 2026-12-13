#!/usr/bin/env python3
"""Route archives across app versions: an earlier commit's readers against
this tree's writers, and the other way round.

Builds ios-app/tests/route-archive-compatibility/main.swift twice, against
the shared route sources of `--ref` and against this working tree, using each tree's own
`saved-route-detour-acceptance` source list. Each build writes the archives
its version makes from the same inputs (an imported GPX route and a saved
route-service route), then each build decodes all of them: old->old,
old->new, new->old and new->new. Every archive must pass the decoder's
integrity check unchanged.

`--ref` defaults to the commit protocol/fixtures/route-archive-v1/SOURCE
records: the app version before steps were written from the templates. It
is a fixed commit, not a branch, so the baseline stays that version after
this change reaches main; the commit is fetched when a shallow checkout
lacks it. Each tree is read with `git archive`.

With `--update-fixtures`, the two versions' archives are copied to
protocol/fixtures/route-archive-v1/ (main-*.json from the ref, new-*.json
from this tree), which the host tests read without an earlier checkout.
Otherwise the checked-in fixtures are compared with what each version makes.
"""
from __future__ import annotations

import argparse
import io
import json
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
    command = ["xcrun", "swiftc", "-swift-version", "6", "-default-isolation", "MainActor",
               *map(str, group_sources(root)), str(DRIVER), "-o", str(binary)]
    subprocess.run(command, check=True, cwd=root)
    return binary


def recorded_baseline() -> str:
    """The commit that wrote main-*.json, as SOURCE records it."""
    return (FIXTURES / "SOURCE").read_text().split()[-1]


def ensure_commit(ref: str) -> None:
    """Fetch `ref` when it is a commit this checkout does not have (CI checks
    out shallowly)."""
    present = subprocess.run(["git", "cat-file", "-e", f"{ref}^{{commit}}"], cwd=REPO,
                             capture_output=True).returncode == 0
    if not present:
        subprocess.run(["git", "fetch", "--no-tags", "--depth=1", "origin", ref], check=True, cwd=REPO)


def extract(ref: str, destination: Path) -> str:
    ensure_commit(ref)
    sha = subprocess.run(["git", "rev-parse", f"{ref}^{{commit}}"], check=True, cwd=REPO,
                         capture_output=True, text=True).stdout.strip()
    archive = subprocess.run(["git", "archive", sha, "ios-app/BikeComputer", "tools/development"],
                             check=True, cwd=REPO, capture_output=True).stdout
    with tarfile.open(fileobj=io.BytesIO(archive)) as tar:
        tar.extractall(destination, filter="data")
    return sha


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--ref", help="the earlier version (default: the commit SOURCE records)")
    parser.add_argument("--new-ref", help="build the new side from this commit instead of the working tree")
    parser.add_argument("--update-fixtures", action="store_true")
    args = parser.parse_args()

    with tempfile.TemporaryDirectory(prefix="route-archive-compat-") as scratch:
        scratch_path = Path(scratch)
        old_root = scratch_path / "old"
        old_root.mkdir()
        sha = extract(args.ref or recorded_baseline(), old_root)
        new_root = REPO
        if args.new_ref:
            new_root = scratch_path / "new"
            new_root.mkdir()
            extract(args.new_ref, new_root)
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
            print(f"== {reader} reader ({sha[:12] if reader == 'main' else args.new_ref or 'this tree'})", flush=True)
            if subprocess.run([str(binaries[reader]), "check", *map(str, files)]).returncode != 0:
                failures += 1

        if args.new_ref:
            pass
        elif args.update_fixtures:
            FIXTURES.mkdir(parents=True, exist_ok=True)
            for writer in ("main", "new"):
                for archive in ARCHIVES:
                    shutil.copyfile(made[writer] / archive, FIXTURES / f"{writer}-{archive}")
            (FIXTURES / "SOURCE").write_text(f"main-*.json written by {sha}\n")
        else:
            for writer in ("main", "new"):
                for archive in ARCHIVES:
                    fixture = FIXTURES / f"{writer}-{archive}"
                    if writer == "main" and (FIXTURES / "SOURCE").read_text().split()[-1] != sha:
                        continue
                    if not fixture.exists() or fixture.read_bytes() != (made[writer] / archive).read_bytes():
                        print(f"FAIL {fixture.relative_to(REPO)} differs from what {writer} writes")
                        failures += 1
        print("route archive compatibility:", "FAILED" if failures else "passed")
        return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
