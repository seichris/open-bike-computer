"""Publish and consume verified firmware core entries as workflow artifacts.

The Actions cache is scoped to a branch and capped per repository, so cores
built on pull requests never warm other pull requests and five 1.75-inch cores
do not fit the cap. Workflow artifacts have neither limit. The dedicated warmer
on ``main`` publishes each verified core entry as an artifact. Pull requests
restore that entry before building. Only artifacts that a
run of this repository's own ``main`` branch uploaded are consumed, and
``build_firmware.py`` still verifies every restored entry before using it.
"""
from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import http.client
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
import zipfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

KEY_PATTERN = re.compile(r"[0-9a-f]{64}")
ENTRY_FILES = {"transport.json", "core"}


def parse_timestamp(value):
    if not isinstance(value, str):
        return None
    try:
        parsed = dt.datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError:
        return None
    return parsed if parsed.tzinfo is not None else None


def select_artifact(artifacts, *, name, repository_id, branch, now, max_age):
    """Return the newest non-expired artifact that a run of ``branch`` in this repository uploaded."""
    candidates = []
    expirations = {}
    for artifact in artifacts:
        run = artifact.get("workflow_run")
        if not isinstance(run, dict):
            continue
        created = parse_timestamp(artifact.get("created_at"))
        if (
            artifact.get("name") != name
            or artifact.get("expired") is not False
            or type(artifact.get("id")) is not int
            or type(run.get("id")) is not int
            or run.get("head_branch") != branch
            # A fork keeps its own repository id, so its artifacts never match.
            or run.get("head_repository_id") != repository_id
            or run.get("repository_id") != repository_id
            or created is None
        ):
            continue
        candidates.append((created, run["id"], artifact["id"]))
        expirations[artifact["id"]] = parse_timestamp(artifact.get("expires_at"))
    if not candidates:
        return None
    created, run_id, artifact_id = max(candidates)
    expires = expirations[artifact_id]
    return {
        "run_id": run_id,
        "artifact_id": artifact_id,
        "created_at": created.isoformat(),
        "fresh": dt.timedelta(0) <= now - created <= max_age and expires is not None
        and expires > now + dt.timedelta(days=7),
    }


def list_artifacts(repository, name):
    output = subprocess.check_output(
        ["gh", "api", "--paginate", f"repos/{repository}/actions/artifacts?name={name}&per_page=100",
         "--jq", ".artifacts[]"],
        text=True,
    )
    return [json.loads(line) for line in output.splitlines() if line.strip()]


def outputs(values):
    return "".join(f"{key}={value}\n" for key, value in values.items())


def select(args):
    if not re.fullmatch(r"[A-Za-z0-9_.-]{1,200}", args.name):
        raise SystemExit("invalid artifact name")
    artifacts = list_artifacts(args.repository, args.name)
    now = dt.datetime.now(dt.timezone.utc)
    chosen = select_artifact(
        artifacts, name=args.name, repository_id=args.repository_id,
        branch=args.branch, now=now, max_age=dt.timedelta(days=args.max_age_days),
    )
    if chosen is None:
        return outputs({"found": "false", "fresh": "false", "run-id": "", "artifact-id": "", "created-at": ""})
    artifact = next(a for a in artifacts if a["id"] == chosen["artifact_id"])
    digest = artifact.get("digest")
    size = artifact.get("size_in_bytes")
    return outputs({
        "found": "true", "run-id": chosen["run_id"], "artifact-id": chosen["artifact_id"],
        "created-at": chosen["created_at"],
        "fresh": "true" if chosen["fresh"] else "false",
        "sha256": digest[7:] if isinstance(digest, str) and re.fullmatch(r"sha256:[0-9a-f]{64}", digest) else "",
        "bytes": size if type(size) is int and size > 0 else "",
    })


def _read_range(stream, target, first, stop, total):
    # gh handles the authenticated API redirect. Never log response headers
    # or pass an API token to a redirected storage URL ourselves.
    status = stream.readline(4096).split()
    if len(status) < 2 or status[1] != b"206":
        raise OSError("byte ranges unavailable")
    headers = http.client.parse_headers(stream)
    if headers.get("Content-Range") != f"bytes {first}-{stop-1}/{total}":
        raise OSError("unexpected artifact range")
    target.seek(first)
    remaining = stop - first
    while remaining:
        block = stream.read(min(1024 * 1024, remaining))
        if not block:
            raise OSError("truncated range")
        target.write(block)
        remaining -= len(block)
    if stream.read(1):
        raise OSError("oversized range")


def _fetch_range(endpoint, path, first, stop, total):
    with path.open("r+b") as target, subprocess.Popen(
        ["gh", "api", "--include", "-H", f"Range: bytes={first}-{stop-1}", endpoint],
        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
    ) as process:
        timer = threading.Timer(90, process.kill)
        timer.start()
        try:
            _read_range(process.stdout, target, first, stop, total)
            if process.wait():
                raise OSError("artifact transfer failed")
        finally:
            timer.cancel()
            if process.poll() is None:
                process.kill()


def download(args):
    """Only transport failures may fall back to the pinned download action."""
    if not args.sha256 or not args.size:
        return outputs({"ready": "false"})
    if not KEY_PATTERN.fullmatch(args.sha256) or not re.fullmatch(r"[1-9][0-9]*", args.size):
        raise SystemExit("invalid artifact metadata")
    size = int(args.size)
    if size < 4 or size > 8 * 1024**3 or args.artifact_id <= 0:
        raise SystemExit("invalid artifact size or ID")
    endpoint = f"repos/{args.repository}/actions/artifacts/{args.artifact_id}/zip"
    output = Path(args.archive)
    output.parent.mkdir(parents=True, exist_ok=True)
    started = time.monotonic()
    with tempfile.TemporaryDirectory(dir=output.parent) as temp:
        path = Path(temp) / "core.zip"
        path.touch()
        try:
            with ThreadPoolExecutor(max_workers=4) as pool:
                tasks = [pool.submit(_fetch_range, endpoint, path, i * size // 4, (i+1) * size // 4, size)
                         for i in range(4)]
                for task in tasks:
                    task.result()
        except (OSError, http.client.HTTPException):
            print("Core range transfer unavailable, using the download action", file=sys.stderr)
            return outputs({"ready": "false"})
        digest = hashlib.sha256()
        with path.open("rb") as stream:
            for chunk in iter(lambda: stream.read(1024 * 1024), b""):
                digest.update(chunk)
        if path.stat().st_size != size or digest.hexdigest() != args.sha256:
            raise SystemExit("core artifact ZIP digest mismatch")
        with zipfile.ZipFile(path) as archive:
            if archive.namelist() != ["firmware-core-entry.tar"]:
                raise SystemExit("unexpected core artifact ZIP contents")
            entry = archive.infolist()[0]
            if entry.file_size > 8 * 1024**3:
                raise SystemExit("oversized core artifact")
            with archive.open(entry) as source, output.open("xb") as target:
                shutil.copyfileobj(source, target, length=1024 * 1024)
    return outputs({"ready": "true", "download-ms": round((time.monotonic() - started) * 1000)})


def _entry_members(archive: tarfile.TarFile):
    """Validate that an archive holds exactly one shared core entry and return its key."""
    keys = set()
    for member in archive.getmembers():
        parts = Path(member.name).parts
        if (
            not parts or member.name.startswith("/") or ".." in parts or "." in parts[1:]
            or not (member.isdir() or member.isreg())
            or not KEY_PATTERN.fullmatch(parts[0])
            or (len(parts) > 1 and parts[1] not in ENTRY_FILES)
            or (parts[1:2] == ("transport.json",) and (len(parts) != 2 or not member.isreg()))
            or (parts[1:2] == ("core",) and (len(parts) > 3 or (len(parts) == 2 and not member.isdir())))
            or (len(parts) == 1 and not member.isdir())
        ):
            raise SystemExit(f"core artifact contains an unexpected member: {member.name}")
        keys.add(parts[0])
    if len(keys) != 1:
        raise SystemExit("core artifact must contain exactly one core entry")
    return keys.pop()


def _seal(path: Path):
    for child in sorted(path.rglob("*"), reverse=True):
        if child.is_symlink():
            raise SystemExit(f"core entry contains a symlink: {child}")
        child.chmod(0o555 if child.is_dir() else 0o444)
    path.chmod(0o555)


def install(args):
    root = Path(args.root)
    if root.exists() and (root.is_symlink() or not root.is_dir()):
        raise SystemExit("core cache root is not a directory")
    for directory in (root.parent.parent, root.parent, root):
        directory.mkdir(parents=True, exist_ok=True)
        directory.chmod(0o755)
    with tarfile.open(args.archive, "r:") as archive:
        key = _entry_members(archive)
        destination = root / key
        if os.path.lexists(destination):
            return outputs({"installed": "false", "request-key": key})
        archive.extractall(root, filter="data")
    if {child.name for child in destination.iterdir()} != ENTRY_FILES:
        raise SystemExit("core entry is incomplete")
    _seal(destination)
    transport = json.loads((destination / "transport.json").read_text(encoding="utf-8"))
    installed_key = transport.get("coreInputKey")
    if not isinstance(installed_key, str) or not KEY_PATTERN.fullmatch(installed_key):
        raise SystemExit("invalid installed core identity")
    return outputs({"installed": "true", "request-key": key, "core-input-key": installed_key})


def _published_entry(root: Path, core_input_key: str) -> Path:
    """Return the shared entry that the build with this core input key published.

    ``build_firmware.py`` names a shared entry by its request key, which a new
    worktree can compute before generated SDK sidecars exist. Only the entry's
    ``transport.json`` records the attested build's core input key.
    """
    if root.is_symlink() or not root.is_dir():
        raise SystemExit("verified core entry is missing or incomplete")
    matches = []
    for entry in sorted(root.iterdir()):
        if not KEY_PATTERN.fullmatch(entry.name):
            continue  # The publisher's lock and temporary directories.
        metadata = entry / "transport.json"
        if (
            entry.is_symlink() or not entry.is_dir() or {child.name for child in entry.iterdir()} != ENTRY_FILES
            or metadata.is_symlink() or not metadata.is_file() or metadata.stat().st_size > 1024 * 1024
        ):
            raise SystemExit(f"shared core entry is incomplete: {entry.name}")
        try:
            transport = json.loads(metadata.read_text(encoding="utf-8"))
        except (OSError, UnicodeDecodeError, json.JSONDecodeError):
            transport = None
        if not isinstance(transport, dict) or transport.get("requestKey") != entry.name:
            raise SystemExit(f"shared core entry has invalid transport metadata: {entry.name}")
        if transport.get("coreInputKey") == core_input_key:
            matches.append(entry)
    if len(matches) != 1:
        raise SystemExit("verified core entry is missing or incomplete" if not matches
                         else "several shared core entries record this core input key")
    return matches[0]


def pack(args):
    if not KEY_PATTERN.fullmatch(args.key):
        raise SystemExit("invalid core input key")
    entry = _published_entry(Path(args.root), args.key)
    output = Path(args.output)
    output.parent.mkdir(parents=True, exist_ok=True)
    # Store modes only: the receiving runner owns whatever it extracts.
    with tarfile.open(output, "w:") as archive:
        for path in sorted(entry.rglob("*")):
            if path.is_symlink() or not (path.is_dir() or path.is_file()):
                raise SystemExit(f"core entry contains an unsupported file: {path}")
        # Keep the request-key name: consumers look the entry up by request key.
        archive.add(entry, arcname=entry.name, recursive=True)
    return outputs({"archive": str(output), "bytes": output.stat().st_size, "request-key": entry.name})


def identity(args):
    manifest_path = Path(args.project) / ".pio/open-bike-build/builds" / args.environment / "current.json"
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    key = manifest.get("coreInputKey")
    if (
        manifest.get("environment") != args.environment or manifest.get("uploadEligible") is not True
        or not isinstance(key, str) or not KEY_PATTERN.fullmatch(key)
    ):
        raise SystemExit("requires a successful attested build manifest with a core identity")
    label = manifest.get("coreCache")
    # A lookup alone proves nothing about which entry the build consumed.
    reuse = (args.force_refresh == "false" and args.fresh == "true"
             and label == "hit" and args.restored_key == key)
    return outputs({"core-input-key": key, "core-cache": label if isinstance(label, str) and label else "unknown",
                    "publish": "false" if reuse else "true"})


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    commands = parser.add_subparsers(dest="command", required=True)
    select_parser = commands.add_parser("select", help="find the newest core entry published from the trusted branch")
    select_parser.add_argument("--repository", default=os.environ.get("GITHUB_REPOSITORY", ""))
    select_parser.add_argument("--repository-id", type=int, required=True)
    select_parser.add_argument("--name", required=True)
    select_parser.add_argument("--branch", default="main")
    select_parser.add_argument("--max-age-days", type=int, default=7)
    select_parser.set_defaults(run=select)
    transfer = commands.add_parser("download", help="download and verify the selected artifact ZIP in parallel")
    transfer.add_argument("--repository", default=os.environ.get("GITHUB_REPOSITORY", ""))
    transfer.add_argument("--artifact-id", type=int, required=True)
    transfer.add_argument("--bytes", dest="size", required=True)
    transfer.add_argument("--sha256", required=True)
    transfer.add_argument("--archive", required=True)
    transfer.set_defaults(run=download)
    install_parser = commands.add_parser("install", help="place a downloaded core entry into the shared cache root")
    install_parser.add_argument("--archive", required=True)
    install_parser.add_argument("--root", required=True, help="cores-v1/<environment> directory")
    install_parser.set_defaults(run=install)
    pack_parser = commands.add_parser("pack", help="archive the verified core entry an attested build published")
    pack_parser.add_argument("--root", required=True)
    pack_parser.add_argument("--key", required=True, help="core input key from the attested build manifest")
    pack_parser.add_argument("--output", required=True)
    pack_parser.set_defaults(run=pack)
    identity_parser = commands.add_parser("identity", help="read the core identity of the attested build")
    identity_parser.add_argument("--project", default="esp32")
    identity_parser.add_argument("--environment", required=True)
    identity_parser.add_argument("--restored-key", default="")
    identity_parser.add_argument("--fresh", default="")
    identity_parser.add_argument("--force-refresh", default="false")
    identity_parser.set_defaults(run=identity)
    args = parser.parse_args(argv)
    sys.stdout.write(args.run(args))
    return 0


if __name__ == "__main__":
    sys.exit(main())
