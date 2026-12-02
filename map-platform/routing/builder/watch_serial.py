#!/usr/bin/env python3
"""Watch a planet build through the builder's serial console, without SSH.

The builder's serial console carries its journal, so it shows systemd start,
finish or fail every `bicino-planet-*` unit of the chain. Reading it takes
gcloud and nothing else: no SSH, no VPS, no Tailscale. Run it where gcloud is
signed in, detached from any session (the README says how):

    python3 watch_serial.py --job x8-261116 --max-hours 14 --log DIR/watch.log --state DIR/state.json
    python3 watch_serial.py --state DIR/state.json --show

The first form polls the console and exits with:

    0   bicino-planet-result finished and no unit has failed
    5   a unit failed; the log and the state file name it
    6   the deadline passed first
    7   the console could not be read several times in a row
    8   the VM does not exist any more, or is no longer running

The second form prints what a state file holds. It exits with the watch's
own status once the watch has ended, with 3 while a watcher is polling, and
with 7 when the file says "running" but no watcher holds it, or the one that
holds it has stopped writing it.

The console shows what systemd says about the units, not the stages'
markers. A unit also finishes when its stage was skipped, and exit 0 does not
say whether the gate met its targets: builder_status.py and
export/result.json do.

A chain that is started again with install-chain.sh --start, after a stage
failed, is seen on the console as well: the failures before that start no
longer count, and a unit that fails after it ends the watch again.

The script this replaces ran as the child of a desktop session and died with
it, and an earlier watcher read eight hours of silence as "still running".
So every poll is a line in the log, the state file is rewritten at every
poll, a read that fails is counted and never taken for progress, and --show
says when nobody is writing the state file. A watcher that is started again
reads on from the offset in its state file.

Only the standard library is used.
"""

from __future__ import annotations

import argparse
import calendar
import fcntl
import json
import os
import re
import subprocess
import sys
import time
from pathlib import Path

SCHEMA = "bicino-planet-serial-watch-v1"
EXIT_FINISHED, EXIT_USAGE, EXIT_RUNNING, EXIT_FAILED, EXIT_DEADLINE, EXIT_UNREADABLE, EXIT_GONE = 0, 2, 3, 5, 6, 7, 8
VERDICT_EXITS = {"finished": EXIT_FINISHED, "failed": EXIT_FAILED, "deadline": EXIT_DEADLINE,
                 "unreadable": EXIT_UNREADABLE, "vm-gone": EXIT_GONE, "vm-stopped": EXIT_GONE}
RESULT_UNIT = "bicino-planet-result"
# The sampler is no stage and restarts itself: its failures are logged and decide nothing.
SAMPLER_UNIT = "bicino-planet-sampler"
# A VM that is still being created has no console yet. Every other status has stopped building.
LIVE_STATUSES = ("PROVISIONING", "STAGING", "RUNNING")
# provision.sh's rule for --job, and its name for the VM.
JOB = re.compile(r"[a-z0-9][a-z0-9-]{1,30}")
INSTANCE_PREFIX = "bicino-valhalla-"
# A line that never ends is not kept for ever.
PENDING_LIMIT = 8192

# The journal as the console of an Ubuntu 24.04 builder carries it, after a stamp and the host's name:
#   2026-12-01T06:41:33.349651+00:00 bicino-valhalla-x8-261116 systemd[1]: Finished bicino-planet-download.service - …
#   … systemd[1]: bicino-planet-download.service: Failed with result 'exit-code'.
SYSTEMD_LINE = re.compile(
    r"(?:(?P<time>\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)(?:\.\d+)?(?P<zone>Z|[+-]\d\d:\d\d)\s+\S+\s+)?"
    r"systemd\[1\]: (?:(?P<verb>Starting|Started|Finished|Stopped|Failed to start|Dependency failed for) )?"
    r"(?P<unit>bicino-planet-[A-Za-z0-9_@-]+)\.service(?:: (?P<says>.*))?")
# What systemd says of a unit that is failing. A main process that exits with 0 is no failure.
FAILURE = re.compile(r"Failed with result '[^']*'|(?:Main|Control) process exited, code=\w+, status=(?!0/SUCCESS)\S+"
                     r"|[\w-]+ operation timed out")
TIME = re.compile(r"(\d{4}-\d\d-\d\d)[T ](\d\d:\d\d)(:\d\d)?(Z|[+-]\d\d:\d\d)")
# gcloud names the next offset on stderr, and the oldest byte it still had when the console has dropped some.
NEXT_OFFSET = re.compile(r"--start=(\d+)")
OLDEST_OFFSET = re.compile(r"oldest byte of output returned was at offset (\d+)")


class Unreadable(Exception):
    """gcloud gave no usable answer."""


class Gone(Exception):
    """The VM does not exist."""


def stamp(seconds):
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(seconds))


def parse_time(text):
    """Seconds since 1970 of a time with its zone, such as 2026-12-01T19:30:00Z; ValueError otherwise."""
    found = TIME.fullmatch(text.strip())
    if not found:
        raise ValueError(f"not a time with a zone, such as 2026-12-01T19:30:00Z: {text}")
    date, clock, seconds, zone = found.groups()
    moment = calendar.timegm(time.strptime(f"{date}T{clock}{seconds or ':00'}", "%Y-%m-%dT%H:%M:%S"))
    if zone != "Z":
        moment -= (-1 if zone[0] == "-" else 1) * (int(zone[1:3]) * 3600 + int(zone[4:6]) * 60)
    return moment


def parse_line(line):
    """The unit event in one console line, as (unit, kind, time, detail), or None.

    The kind is started, finished, stopped or failed. The time is the
    journal's, in UTC, or None for a line without a stamp.
    """
    found = SYSTEMD_LINE.search(line)
    if not found:
        return None
    verb, says = found["verb"], found["says"]
    if verb in ("Starting", "Started"):
        kind, detail = "started", None
    elif verb in ("Finished", "Stopped"):
        kind, detail = verb.lower(), None
    elif verb:
        kind, detail = "failed", verb.replace(" for", "")
    elif says and FAILURE.search(says):
        kind, detail = "failed", says.strip().rstrip(".")
    else:
        return None
    at = None
    if found["time"]:
        try:
            at = stamp(parse_time(found["time"] + found["zone"]))
        except ValueError:
            pass
    return found["unit"], kind, at, detail


def chain_started_again(state, name):
    """How this start of a unit shows that the whole chain was started again, or None.

    In one run of the chain systemd starts every unit once, each after the
    units it follows and the result unit after all of them. So a unit that
    starts although it has already finished or failed in this run, and a
    stage that starts once the result unit has, belong to another run:
    someone ran install-chain.sh --start. A stage that starts for the first
    time after another has failed shows nothing of the kind: the stages that
    do not need the failed one go on. Neither does the sampler, which
    restarts itself.
    """
    units, run = state["units"], state["run"]

    def seen(unit):
        """Whether the unit has done anything in this run."""
        return unit in units and units[unit].get("run", run) == run

    if name == SAMPLER_UNIT:
        return None
    if seen(name) and units[name]["state"] in ("finished", "failed"):
        return f"{name} starts again after it {units[name]['state']}"
    if name != RESULT_UNIT and seen(RESULT_UNIT):
        return f"{name} starts after {RESULT_UNIT} did"
    return None


def begin_run(state, sign, at):
    """Take the chain as started again; returns the line for the log.

    install-chain.sh forgets every failure before it starts the chain
    (`systemctl reset-failed`), and the result unit then starts every unit
    that is not running. So no failure seen so far is current: each of those
    units waits to start again, behind the units it follows, and the result
    unit waits for all of them, whatever its last run said. A unit that fails
    after this is failed again.
    """
    units = state["units"]
    dropped = sorted(other for other, unit in units.items() if unit["state"] == "failed" and other != SAMPLER_UNIT)
    for other in (*dropped, RESULT_UNIT):
        if other in units:
            units[other]["state"] = "waiting"
    state.update(run=state["run"] + 1, restartedAt=at)
    return (f"the chain was started again at {at}: {sign}. "
            + (f"The failures before it no longer count: {', '.join(dropped)}" if dropped else "No unit was failed"))


def apply(state, event, seen):
    """Record one event in the state; returns the lines for the log.

    An event without a stamp of its own gets the time it was read.
    """
    name, kind, at, detail = event
    at = at or seen
    if kind == "stopped":
        # install-chain.sh --start stops the units of finished stages. A stage
        # that is stopped while it runs fails as well, and that line decides.
        return [f"{name} stopped at {at}"]
    sign = chain_started_again(state, name) if kind == "started" else None
    lines = [begin_run(state, sign, at)] if sign else []
    unit = state["units"].setdefault(name, {"state": None, "startedAt": None, "finishedAt": None, "failedAt": None,
                                            "failure": None})
    # The run of the chain in which the unit last did anything.
    unit["run"] = state["run"]
    if kind == "started":
        unit.update(state="running", startedAt=at, finishedAt=None, failedAt=None, failure=None)
        return [*lines, f"{name} started at {at}"]
    if kind == "finished":
        unit.update(state="finished", finishedAt=at)
        return [f"{name} finished at {at}"]
    # systemd says several things of one failure: keep each once.
    earlier = unit["failure"] if unit["state"] == "failed" else None
    unit.update(state="failed", failedAt=at if earlier is None else unit["failedAt"],
                failure=detail if not earlier else earlier if detail in earlier else f"{earlier}; {detail}")
    return [f"{name} FAILED at {at}: {detail}"]


def judge(units):
    """("failed" or "finished", why) once the units decide the watch, else None."""
    failed = sorted(name for name, unit in units.items() if unit["state"] == "failed" and name != SAMPLER_UNIT)
    if failed:
        return "failed", "; ".join(f"{name} failed at {units[name]['failedAt']}: {units[name]['failure']}"
                                   for name in failed)
    result = units.get(RESULT_UNIT)
    if result and result["state"] == "finished":
        return "finished", f"{RESULT_UNIT} finished at {result['finishedAt']}"
    return None


def position(units):
    """Where the chain stands by the units seen so far, in one line."""
    by_state = {}
    for name, unit in units.items():
        if name != SAMPLER_UNIT or unit["state"] == "failed":
            by_state.setdefault(unit["state"], []).append(name)
    parts = [f"{state} {', '.join(sorted(by_state[state]))}" for state in ("failed", "running", "waiting")
             if state in by_state]
    if "finished" in by_state:
        parts.append(f"{len(by_state['finished'])} finished")
    return "; ".join(parts) or "no unit of the chain seen yet"


def said(value):
    if value is None:
        return ""
    return value.decode(errors="replace") if isinstance(value, bytes) else value


def one_line(text, limit=600):
    """What gcloud printed, on one line of the log, its end kept."""
    text = " | ".join(part.strip() for part in text.splitlines() if part.strip())
    return text if len(text) <= limit else f"…{text[-limit:]}"


def console_command(instance, zone, project, start):
    return ["gcloud", "compute", "instances", "get-serial-port-output", instance,
            "--zone", zone, "--project", project, f"--start={start}"]


def status_command(instance, zone, project):
    return ["gcloud", "compute", "instances", "describe", instance,
            "--zone", zone, "--project", project, "--format=value(status)"]


def ask(command, instance, timeout, runner=subprocess.run):
    """gcloud's answer as (stdout, stderr). Gone when it says the VM is not there, Unreadable for any other failure."""
    try:
        reply = runner(command, capture_output=True, timeout=timeout, stdin=subprocess.DEVNULL)
    except subprocess.TimeoutExpired as error:
        heard = one_line(said(error.stderr) or said(error.stdout))
        raise Unreadable(f"gcloud gave no answer within {timeout} s" + (f": {heard}" if heard else ""))
    except OSError as error:
        raise Unreadable(f"could not run gcloud: {error}")
    out, err = said(reply.stdout), said(reply.stderr)
    if reply.returncode != 0:
        if re.search(rf"instances/{re.escape(instance)}\W+was not found", err):
            raise Gone(one_line(err))
        raise Unreadable(f"gcloud exited with status {reply.returncode}: {one_line(err or out) or 'it printed nothing'}")
    return out, err


def read_console(target, start, timeout, runner=subprocess.run):
    """The console from byte `start`: (text, the next offset, the oldest byte returned if some were lost)."""
    out, err = ask(console_command(*target, start), target[0], timeout, runner)
    following = NEXT_OFFSET.search(err)
    if not following:
        # Without the next offset there is no telling what was read.
        raise Unreadable(f"gcloud named no next offset: {one_line(err) or 'it printed nothing on stderr'}")
    oldest = OLDEST_OFFSET.search(err)
    # gcloud ends what it prints with a newline of its own.
    return out[:-1] if out.endswith("\n") else out, int(following.group(1)), int(oldest.group(1)) if oldest else None


def vm_status(target, timeout, runner=subprocess.run):
    """The VM's status, such as RUNNING or TERMINATED."""
    try:
        out, err = ask(status_command(*target), target[0], timeout, runner)
    except Unreadable as error:
        raise Unreadable(f"the console was read, the VM's status was not: {error}")
    if not out.strip():
        raise Unreadable(f"gcloud named no status for the VM: {one_line(err) or 'it printed nothing'}")
    return out.strip()


def absorb(state, text, following, oldest, seen):
    """Take one read of the console into the state; returns the lines for the log."""
    lines = []
    if following < state["offset"]:
        # Another VM under the same name, or a console that began again.
        lines.append(f"the console ends at offset {following}, before the {state['offset']} already read: "
                     f"it began again. The units seen so far are dropped and the next read starts at 0")
        state.update(offset=0, pending="", units={}, run=1, restartedAt=None)
        return lines
    if oldest is not None and oldest > state["offset"]:
        lines.append(f"the console no longer keeps bytes {state['offset']} to {oldest}: "
                     f"what the units did in them was not seen")
        state["gaps"].append({"from": state["offset"], "to": oldest, "seenAt": seen})
        state["pending"] = ""
    if following != state["offset"]:
        state["lastOutputAt"] = seen
    # A read can end in the middle of a line. The rest of the line comes with the next read.
    *whole, pending = (state["pending"] + text).replace("\r\n", "\n").replace("\r", "\n").split("\n")
    if len(pending) > PENDING_LIMIT:
        whole, pending = [*whole, pending], ""
    for line in whole:
        event = parse_line(line)
        if event:
            lines.extend(apply(state, event, seen))
    state.update(offset=following, pending=pending, lastReadAt=seen)
    return lines


def watch(state, target, deadline, args, log, save, runner, sleep, clock):
    """Poll until the units, the deadline, the VM or gcloud end the watch; returns the exit status."""
    instance, zone, project = target

    def end(verdict, summary):
        state.update(verdict=verdict, exitStatus=VERDICT_EXITS[verdict], summary=summary)
        save()
        log(f"{verdict}, exit {state['exitStatus']}: {summary}")
        return state["exitStatus"]

    misses = 0
    while True:
        seen = stamp(clock())
        try:
            for line in absorb(state, *read_console(target, state["offset"], args.timeout, runner), seen):
                log(line)
            verdict = judge(state["units"])
            if not verdict:
                status = vm_status(target, args.timeout, runner)
                if status not in LIVE_STATUSES:
                    verdict = "vm-stopped", f"{instance} is {status}, not running. Seen before: {position(state['units'])}"
            misses = 0
            state.update(failedReads=0, lastReadError=None, summary=position(state["units"]))
            if verdict:
                return end(*verdict)
            log(f"polled, offset {state['offset']}; {state['summary']}")
        except Gone as error:
            return end("vm-gone", f"{instance} does not exist in {zone} of {project}: deleted, past its 24 h limit, "
                                  f"or never created under that name. Seen before: {position(state['units'])}. "
                                  f"gcloud: {error}")
        except Unreadable as error:
            # Never progress: the chain is not known to be running while this lasts.
            misses += 1
            state.update(failedReads=misses, lastReadError=f"{seen} {error}")
            log(f"read failed ({misses} of {args.max_failed_reads} in a row): {error}")
            if misses >= args.max_failed_reads:
                return end("unreadable", f"{misses} reads in a row failed, the last with: {error}. Not known to be "
                                         f"running. Last read {state['lastReadAt'] or 'never'}: "
                                         f"{position(state['units'])}")
        if clock() >= deadline:
            return end("deadline", f"no result by {stamp(deadline)}: {position(state['units'])}")
        save()
        sleep(args.interval)


def take_lock(state_path):
    """The lock a watcher holds while it writes this state file, or None while another holds it."""
    lock = state_path.with_name(f"{state_path.name}.lock").open("a")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        lock.close()
        return None
    return lock


def write_state(path, state):
    """Replace the file in one step, so a reader never sees half of it."""
    partial = path.with_name(f".{path.name}.{os.getpid()}.partial")
    partial.write_text(json.dumps(state, indent=1) + "\n")
    partial.replace(path)


def read_state(path):
    """The watch a state file holds; ValueError when it holds something else."""
    try:
        state = json.loads(path.read_text())
    except OSError as error:
        raise ValueError(f"cannot read {path}: {error}")
    except ValueError:
        raise ValueError(f"{path} is not JSON")
    if not isinstance(state, dict) or state.get("schema") != SCHEMA or not isinstance(state.get("units"), dict) \
            or not isinstance(state.get("offset"), int) or state.get("verdict") not in ("running", *VERDICT_EXITS):
        raise ValueError(f"{path} is not a {SCHEMA} file")
    return state


def describe(state):
    """A state file for a reader: the verdict, the last read and every unit."""
    lines = [f"{state['instance']}: {state['verdict']}. {state.get('summary') or position(state['units'])}",
             f"  console read {state.get('lastReadAt') or 'never'} up to offset {state['offset']}, "
             f"its last new output {state.get('lastOutputAt') or 'never'}; deadline {state.get('deadline')}"]
    if state.get("lastReadError"):
        lines.append(f"  {state.get('failedReads')} failed reads in a row, the last: {state['lastReadError']}")
    for gap in state.get("gaps") or []:
        lines.append(f"  not seen: bytes {gap['from']} to {gap['to']}, which the console no longer kept")
    width = max((len(name) for name in state["units"]), default=0)
    for name, unit in sorted(state["units"].items(), key=lambda item: (item[1]["startedAt"] or "", item[0])):
        if unit["state"] == "failed":
            detail = f"{unit['failedAt']}: {unit['failure']}"
        elif unit["state"] == "waiting":
            before = (f"failed at {unit['failedAt']}: {unit['failure']}" if unit["failedAt"]
                      else f"finished at {unit['finishedAt']}" if unit["finishedAt"] else f"started at {unit['startedAt']}")
            detail = f"to start again, since the chain was started again at {state.get('restartedAt')}; it {before}"
        elif unit["state"] == "finished":
            detail = f"{unit['finishedAt']}, started {unit['startedAt'] or 'before the watch'}"
        else:
            detail = f"since {unit['startedAt']}"
        lines.append(f"  {name:<{width}}  {unit['state']:<8}  {detail}")
    return "\n".join(lines)


def show(path, clock=time.time):
    """Print a state file; the exit status says whether its watch ended, runs, or was left alone."""
    try:
        state = read_state(path)
    except ValueError as error:
        print(f"no usable state: {error}", file=sys.stderr)
        return EXIT_UNREADABLE
    print(describe(state))
    if state["verdict"] != "running":
        return VERDICT_EXITS[state["verdict"]]
    watcher = state.get("watcher") or {}
    try:
        lock = take_lock(path)
    except OSError as error:
        print(f"NOT KNOWN TO BE WATCHED: cannot ask for the lock beside {path}: {error}", file=sys.stderr)
        return EXIT_UNREADABLE
    if lock is None:
        # A watcher writes the file at every poll. One that holds it and does
        # not write is stopped with its machine: a Mac that sleeps polls nothing.
        try:
            silent = clock() - parse_time(state.get("updatedAt") or "")
            allowed = watcher["intervalSeconds"] + 2 * watcher["timeoutSeconds"] + 30
        except (KeyError, TypeError, ValueError):
            silent, allowed = None, 0
        if silent is None or silent > allowed:
            print(f"NOT POLLING: watcher {watcher.get('pid')} holds {path} but last wrote it at "
                  f"{state.get('updatedAt')}. The build is not known to be running. Is this machine going to sleep?",
                  file=sys.stderr)
            return EXIT_UNREADABLE
        print(f"  watcher {watcher.get('pid')} is polling every {watcher['intervalSeconds']} s, "
              f"the last time at {state['updatedAt']}")
        return EXIT_RUNNING
    lock.close()
    print(f"NOT WATCHED: {path} says running, but no watcher holds it (the last was process {watcher.get('pid')}). "
          f"The build is not known to be running. Start the watcher again with the same --state.", file=sys.stderr)
    return EXIT_UNREADABLE


def main(argv=None, runner=subprocess.run, sleep=time.sleep, clock=time.time):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    name = parser.add_mutually_exclusive_group()
    name.add_argument("--job", help=f"The build's job; the VM is {INSTANCE_PREFIX}JOB, as provision.sh names it")
    name.add_argument("--instance", help="The VM's name, when it is not named after a job")
    parser.add_argument("--zone", default="europe-west4-b", help="The VM's zone (default: provision.sh's)")
    parser.add_argument("--project", default="chiho-prod", help="The VM's project (default: provision.sh's)")
    until = parser.add_mutually_exclusive_group()
    until.add_argument("--deadline", help="Give up with exit 6 at this time, such as 2026-12-01T19:30:00Z")
    until.add_argument("--max-hours", type=float, help="Give up with exit 6 this long after the watch first "
                       "started (default: 24, the VM's own limit). A watcher that resumes keeps counting")
    parser.add_argument("--interval", type=int, default=120, help="Seconds between polls (default: 120)")
    parser.add_argument("--timeout", type=int, default=120, help="Seconds to wait for one gcloud answer")
    parser.add_argument("--max-failed-reads", type=int, default=5,
                        help="Give up with exit 7 after this many failed reads in a row (default: 5)")
    parser.add_argument("--start", type=int, help="Read the console from this byte and forget an earlier watch "
                        "(default: where the state file stopped, else 0)")
    parser.add_argument("--log", help="Append one line per poll and per event to this file instead of printing it")
    parser.add_argument("--state", help="Keep the watch's state in this JSON file, and resume from it")
    parser.add_argument("--show", action="store_true", help="Print what the --state file holds, and stop")
    args = parser.parse_args(argv)
    state_path = Path(args.state).expanduser() if args.state else None
    log_path = Path(args.log).expanduser() if args.log else None
    if args.show:
        if state_path is None:
            parser.error("--show reads the file named by --state")
        return show(state_path, clock)
    if args.job and not JOB.fullmatch(args.job):
        parser.error("--job takes the name the builder was provisioned with, such as r400-261116")
    instance = f"{INSTANCE_PREFIX}{args.job}" if args.job else args.instance
    if not instance:
        parser.error("name the builder with --job or --instance")
    if args.interval < 10 or args.timeout < 5 or args.max_failed_reads < 1:
        parser.error("--interval must be at least 10, --timeout at least 5 and --max-failed-reads at least 1")
    if (args.start is not None and args.start < 0) or (args.max_hours is not None and args.max_hours <= 0):
        parser.error("--start and --max-hours take numbers above zero")
    try:
        deadline = parse_time(args.deadline) if args.deadline else None
    except ValueError as error:
        parser.error(f"--deadline: {error}")
    target = (instance, args.zone, args.project)

    lock = saved = None
    if state_path is not None:
        state_path.parent.mkdir(parents=True, exist_ok=True)
        lock = take_lock(state_path)
        if lock is None:
            print(f"error: another watcher is writing {state_path}; ask it with --show", file=sys.stderr)
            return EXIT_USAGE
    try:
        if state_path is not None and state_path.exists():
            try:
                saved = read_state(state_path)
            except ValueError as error:
                print(f"error: {error}. Move it away or name another --state.", file=sys.stderr)
                return EXIT_USAGE
            if (saved.get("instance"), saved.get("zone"), saved.get("project")) != target:
                print(f"error: {state_path} holds the watch of {saved.get('instance')} in {saved.get('zone')} of "
                      f"{saved.get('project')}, not of {instance}", file=sys.stderr)
                return EXIT_USAGE
        now = clock()
        if saved is None or args.start is not None:
            state = {"schema": SCHEMA, "instance": instance, "zone": args.zone, "project": args.project,
                     "watchingSince": stamp(now), "offset": args.start or 0, "pending": "", "units": {}, "gaps": [],
                     "run": 1, "restartedAt": None, "lastReadAt": None, "lastOutputAt": None}
            opening = f"watching {instance} in {args.zone} of {args.project} from offset {state['offset']}"
        else:
            state = {"watchingSince": stamp(now), "pending": "", "gaps": [], "run": 1, "restartedAt": None, **saved}
            opening = (f"watching {instance} again from offset {state['offset']}, where its state file stopped "
                       f"as {state['verdict']}")
        if deadline is None:
            deadline = parse_time(state["watchingSince"]) + (args.max_hours or 24) * 3600
        state.update(verdict="running", exitStatus=None, summary=position(state["units"]), failedReads=0,
                     lastReadError=None, deadline=stamp(deadline),
                     watcher={"pid": os.getpid(), "startedAt": stamp(now), "intervalSeconds": args.interval,
                              "timeoutSeconds": args.timeout})

        def log(text):
            line = f"{stamp(clock())} {text}"
            if log_path is None:
                print(line, flush=True)
            else:
                with log_path.open("a", encoding="utf-8") as stream:
                    stream.write(line + "\n")

        def save():
            if state_path is not None:
                write_state(state_path, dict(state, updatedAt=stamp(clock())))

        if log_path is not None:
            log_path.parent.mkdir(parents=True, exist_ok=True)
        log(f"{opening} until {state['deadline']}, every {args.interval} s")
        save()
        try:
            return watch(state, target, deadline, args, log, save, runner, sleep, clock)
        except KeyboardInterrupt:
            log("stopped by hand: the build is no longer watched")
            return 130
    finally:
        if lock is not None:
            lock.close()


if __name__ == "__main__":
    sys.exit(main())
