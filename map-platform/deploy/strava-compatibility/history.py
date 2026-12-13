"""Verify or export the retired Strava controller's validation context offline."""

import argparse
import hashlib
from pathlib import Path
import subprocess


ROOT = Path(__file__).resolve().parents[3]
# Controller source recorded in the first open-access promotion (8e205c606).
SOURCE = "a41c1b395a803a8f929a71daa626be379459838b"
PROFILE = "map-platform/deploy/strava-compatibility"
MANIFEST = f"{PROFILE}/overlay.sha256"
OVERLAY = {
    **{f"/app/map-platform/backend/map_platform/{name}.py":
       f"map-platform/backend/map_platform/{name}.py"
       for name in ("api", "strava_development", "strava_integrations")},
    "/opt/bicino-strava/role_guard.py": "map-platform/deploy/client-compatibility/role_guard.py",
}
FILES = (
    *OVERLAY.values(), MANIFEST, f"{PROFILE}/Dockerfile", f"{PROFILE}/test_runtime.py",
    *(f"map-platform/backend/tests/{name}.py" for name in (
        "test_strava_api", "test_strava_integrations", "test_strava_client", "app_attest_support",
    )),
)


def verify(files: dict[str, bytes]) -> None:
    expected = "".join(
        f"{hashlib.sha256(files[path]).hexdigest()}  {destination}\n"
        for destination, path in OVERLAY.items()
    ).encode()
    if files[MANIFEST] != expected or (ROOT / MANIFEST).read_bytes() != expected:
        raise ValueError("historical Strava overlay checksum mismatch")


def historical_files() -> dict[str, bytes]:
    # All files, including tests and the base digest, come from one commit.
    # A shallow checkout missing that commit must never fall back to HEAD.
    files = {
        path: subprocess.check_output(
            ["git", "--no-replace-objects", "cat-file", "blob", f"{SOURCE}:{path}"], cwd=ROOT
        )
        for path in FILES
    }
    verify(files)
    return files


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--export", type=Path, help="new directory for validation only")
    args = parser.parse_args()
    files = historical_files()
    if args.export:
        args.export.mkdir(mode=0o700)
        for name, data in files.items():
            target = args.export / name
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(data)
    print(f"Verified historical Strava validation inputs at {SOURCE}")
