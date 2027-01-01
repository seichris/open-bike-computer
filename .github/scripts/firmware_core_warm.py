"""Plan main-only core builds before allocating firmware runners."""
import datetime as dt
import json
import os
import re
import subprocess

from changed_components import FIRMWARE_TARGETS, changed_paths, select_firmware_targets
from ci_scopes import firmware_targets
from diagnostic_changes import changed
from firmware_core_artifact import list_artifacts, select_artifact


def plan(event, hardware, paths, weekly_changed, fresh):
    primary = FIRMWARE_TARGETS['175']
    supported = select_firmware_targets('all')
    every = tuple(t for group in FIRMWARE_TARGETS.values() for t in group)
    if event == 'workflow_dispatch':
        # Explicit backfill also repairs a corrupt but recent transport.
        return every if hardware == 'every' else FIRMWARE_TARGETS[hardware]
    if event == 'schedule':
        if weekly_changed:
            # Both shipping families, even if the core was already fresh.
            return supported
        candidates = primary
    elif event == 'push':
        affected = firmware_targets(paths, primary)
        candidates = [t for t in every if t in primary or t in affected]
    else:
        raise ValueError(f'Unexpected warm event: {event}')
    return tuple(t for t in candidates if not fresh(t))


def previous_schedule(repo):
    try:
        return subprocess.check_output([
            'gh', 'api', f'repos/{repo}/actions/workflows/firmware-core-warm.yml/runs'
            '?event=schedule&branch=main&status=success&per_page=1',
            '--jq', '.workflow_runs[0].head_sha // empty',
        ], text=True).strip()
    except subprocess.CalledProcessError:
        return ''  # Unknown baseline requires qualification.


def ensure_baseline(sha):
    """Two-tree diffs only need the endpoints, even for a multi-commit push."""
    if not re.fullmatch(r'[0-9a-f]{40}', sha) or sha == '0' * 40:
        return False
    try:
        if subprocess.run(['git', 'cat-file', '-e', sha + '^{commit}'],
                          stderr=subprocess.DEVNULL).returncode:
            subprocess.run(['git', 'fetch', '--no-tags', '--depth=1', 'origin', sha],
                           check=True)
        return True
    except (OSError, subprocess.CalledProcessError):
        return False


def select_targets(event, hardware, base, head, fresh):
    paths = None
    if event == 'push':
        try:
            if not ensure_baseline(base):
                raise ValueError('missing push baseline')
            paths = [p for p in changed_paths(event, base, head)
                     if p.startswith(('esp32/', '.github/'))]
        except (OSError, ValueError, subprocess.CalledProcessError):
            # Include experimental boards too when the affected paths are unknown.
            return plan('workflow_dispatch', 'every', None, False, fresh)
    weekly = event == 'schedule' and (not ensure_baseline(base) or changed(base, head))
    return plan(event, hardware, paths, weekly, fresh)


def main():
    env = os.environ
    event = env['GITHUB_EVENT_NAME']
    repo = env['GITHUB_REPOSITORY']
    if env['GITHUB_REF'] != 'refs/heads/main' or not env['CORE_HASH']:
        raise SystemExit('Expected main and a core input hash')
    base = previous_schedule(repo) if event == 'schedule' else env.get('BEFORE', '')

    def fresh(target):
        name = f"firmware-core-{env['RUNNER_OS']}-{env['RUNNER_ARCH']}-{target}-{env['CORE_HASH']}"
        try:
            artifact = select_artifact(list_artifacts(repo, name), name=name,
                repository_id=int(env['REPOSITORY_ID']), branch='main',
                now=dt.datetime.now(dt.timezone.utc), max_age=dt.timedelta(days=6))
        except (subprocess.CalledProcessError, json.JSONDecodeError):
            return False  # A lookup failure only costs a build.
        return bool(artifact and artifact['fresh'])

    targets = select_targets(event, env['HARDWARE'], base, env['GITHUB_SHA'], fresh)
    print('targets=' + json.dumps(targets, separators=(',', ':')))


if __name__ == '__main__':
    main()
