"""Forward net main-branch lock changes to Coolify's signed GitHub receiver."""
from __future__ import annotations

import hashlib
import hmac
import http.client
import json
import os
import re
import subprocess
import uuid

REPOSITORY = "seichris/open-bike-computer"
MAIN = "refs/heads/main"
LOCKS = {
    "production": "map-platform/deploy/compose.yaml",
    "development": "map-platform/deploy/compose.development.yaml",
}


def git(*args: str) -> str:
    return subprocess.check_output(["git", *args], text=True)


def changed_channels(before: str, after: str) -> list[str]:
    for sha in (before, after):
        if not re.fullmatch("[0-9a-f]{40}", sha) or sha == "0" * 40:
            raise ValueError("Expected two nonzero push commit IDs")
    # Coolify's manual receiver unions commits[].modified. A main merge into
    # a Dev branch can mention production even when its final tree is identical.
    paths = git("diff", "--no-renames", "--name-only", before, after, "--", *LOCKS.values())
    return [name for name, path in LOCKS.items() if path in paths.splitlines()]


def deployment_channels(before: str, after: str) -> list[str]:
    channels = changed_channels(before, after)
    if not channels:
        return []
    messages = git("log", "--format=%B%x00", f"{before}..{after}").split("\0")
    messages = [m.lower() for m in messages if m.strip()]
    if messages and all("[skip cd]" in m or "[skip ci]" in m for m in messages):
        return []
    # A delayed job or rerun must never roll back a newer lock. The repository
    # is public. Read the current tip without retaining a checkout credential.
    tip = git("ls-remote", "--exit-code", f"https://github.com/{REPOSITORY}.git", MAIN).split()[0]
    if tip != after:
        git("fetch", "--no-tags", f"https://github.com/{REPOSITORY}.git", tip)
        superseded = changed_channels(after, tip)
        channels = [name for name in channels if name not in superseded]
    for name in channels:
        if not git("ls-tree", after, "--", LOCKS[name]).startswith("100644 blob "):
            raise RuntimeError(f"Missing or invalid {name} deployment lock")
    return channels


def payload(after: str, channels: list[str], *, probe: bool) -> bytes:
    if not channels:
        raise ValueError("Refusing to send an unscoped push")
    return json.dumps({
        "ref": MAIN,
        "after": after,
        "repository": {"full_name": REPOSITORY},
        "commits": [{
            "id": after,
            "message": "[skip cd] Check map watch paths" if probe else "Update map deployment locks",
            "modified": [LOCKS[name] for name in channels],
        }],
    }).encode()


def notify(body: bytes, secret: str) -> list[dict]:
    signature = hmac.new(secret.encode(), body, hashlib.sha256).hexdigest()
    connection = http.client.HTTPSConnection("cool.8o.vc", timeout=30)
    try:
        connection.request("POST", "/webhooks/source/github/events/manual", body, {
            "Content-Type": "application/json",
            "X-GitHub-Event": "push",
            "X-GitHub-Delivery": str(uuid.uuid4()),
            "X-Hub-Signature-256": f"sha256={signature}",
        })
        response = connection.getresponse()
        if response.status != 200:
            raise RuntimeError(f"Coolify returned HTTP {response.status}")
        return json.load(response)
    finally:
        connection.close()


def check_response(results: list[dict], apps: dict[str, str], channels: list[str], *, probe: bool) -> None:
    for name, app in apps.items():
        matches = [r for r in results if r.get("application_uuid") == app]
        if len(matches) != 1:
            raise RuntimeError(f"Missing or ambiguous Coolify result for {name}")
        result = matches[0]
        if name not in channels:
            if result.get("status") != "failed" or result.get("details", {}).get("watch_paths") != [LOCKS[name]]:
                raise RuntimeError(f"Expected a watch-path exclusion for {name}")
            print(f"{name} excluded by watch path")
        elif probe:
            if result.get("status") != "skipped" or "[skip cd]" not in result.get("message", ""):
                raise RuntimeError(f"Expected a skipped probe for {name}")
            print(f"{name} matched, deployment explicitly skipped")
        else:
            if result.get("status") != "success" or not result.get("deployment_uuid"):
                raise RuntimeError(f"Coolify did not confirm the {name} deployment")
            print(f"{name} deployment queued")


def main() -> None:
    if os.environ["GITHUB_REPOSITORY"] != REPOSITORY or os.environ["GITHUB_REF"] != MAIN:
        raise RuntimeError("Only the upstream main branch may deploy")
    event = os.environ["GITHUB_EVENT_NAME"]
    secret = os.environ.pop("MAP_WEBHOOK_SECRET")
    apps = {name: os.environ[name.upper() + "_APP"] for name in LOCKS}
    if not secret or not all(apps.values()) or len(set(apps.values())) != len(LOCKS):
        raise RuntimeError("Missing or ambiguous map-deployment configuration")
    after = os.environ["GITHUB_SHA"]
    if git("rev-parse", "HEAD").strip() != after:
        raise RuntimeError("Checkout does not match the event")
    if event == "workflow_dispatch":
        batches = [[name] for name in LOCKS]
    elif event == "push":
        selected = deployment_channels(os.environ["BEFORE"], after)
        if not selected:
            print("No deployment required")
            return
        batches = [selected]
    else:
        raise RuntimeError("Unexpected event")
    for channels in batches:
        probe = event == "workflow_dispatch"
        body = payload(after, channels, probe=probe)
        check_response(notify(body, secret), apps, channels, probe=probe)


if __name__ == "__main__":
    main()
