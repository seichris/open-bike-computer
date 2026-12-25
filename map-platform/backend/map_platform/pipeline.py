from __future__ import annotations

import base64
import codecs
import json
import hashlib
import math
import os
import re
import select
import signal
import sqlite3
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import uuid
import zipfile
from copy import deepcopy
from contextlib import contextmanager, nullcontext
from dataclasses import dataclass, replace
from pathlib import Path
from typing import Any, Callable, Iterable, Mapping

from .artifacts import (
    BIKE_MAP_STREAM_FORMAT,
    BIKE_MAP_STREAM_MEDIA_TYPE,
    ZIP_MEDIA_TYPE,
    ZIP_STORED_FORMAT,
    TOPOGRAPHY_COMPANION_FORMAT,
    TOPOGRAPHY_COMPANION_MEDIA_TYPE,
    ArtifactRecord,
    map_stream_object_key,
    sha256_file,
    topography_companion_object_key,
    zip_object_key,
)
from .manifest import (
    PipelineMetadata,
    build_identity_manifest,
    build_manifest,
    stable_map_id,
    validate_pack_path,
    write_pack_archive,
)
from .map_stream import (
    FIXED_HEADER_BYTES,
    MAX_KEY_ID_BYTES,
    MAX_MANIFEST_BYTES,
    RAW_P256_SIGNATURE_BYTES,
    MapStreamHeader,
    MapStreamSignatureEnvelope,
    canonical_stream_manifest_bytes,
    manifest_receipt,
    signed_manifest_receipt,
    stream_reader_features,
    write_map_stream_artifact,
)
from .map_labels import LABEL_RENDERER_FORMAT_VERSION, renderer_format_version
from .map_buildings import (
    BUILDING_RENDERER_FORMAT_VERSION,
    load_building_calibration_window,
    renderer_includes_buildings,
)
from .map_pois import POI_RENDERER_FORMAT_VERSION, renderer_includes_pois, request_has_contours
from .map_compatibility import (
    MapCompatibilityContract,
    load_map_compatibility_contract,
    request_profile,
)
from .topography_artifacts import (
    TOPOGRAPHY_PROFILE_VERSION,
    TOPOGRAPHY_RENDERER_FORMAT_VERSION,
    renderer_has_buildings,
    renderer_has_labels,
    vector_renderer_format_version,
)
from .topography_cache import ElevationCache
from .preparation_objects import create_preparation_store_from_environment
from .prepared_source_catalog import PreparedSourceCatalog, source_index_location
from .source_merge import UnsafeMerge
from .source_shards import NoShardCoverageError, select_shards
from .topography_companion import validate_companion
from .topography_geometry import compile_contours
from .topography_pack import assemble_topographic_pack
from .topography_pipeline import canonical_bytes as topography_canonical_bytes, contour_sample
from .topography_reuse import sample_matches_input_identity, topography_input_identity, valid_input_identity
from .topography_sources import load_topography_source_policy
from .building_scope import (
    BuildingScopeError,
    GlobalBuildingPlan,
    ScopePlan,
    legacy_building_scope_diagnostics,
    nearby_output_blocks,
    plan_building_chunk_scope,
    plan_global_building_scope,
    plan_building_scope,
    x_to_lon,
    y_to_lat,
)
from .building_orchestration import (
    BlockWorkload,
    BuildingChunkPolicy,
    BuildingChunkPlanningError,
    BuildingPartitionPlan,
    partition_global_building_plan,
)
from .building_cache_receipts import (
    BuildingBlockReceiptError,
    read_building_block_receipts,
)
from .building_artifact_identity import (
    partition_invariant_artifact_identity,
    validate_partition_invariant_artifact_identity,
)
from .building_tasks import (
    BuildingTaskSpec,
    BuildingTaskStoreError,
    BuildingTaskStore,
    MAX_TRANSIENT_TASK_ATTEMPTS,
    StaleLeaseError,
    deterministic_building_task_id,
)
from .building_resource_model import (
    CONSERVATIVE_MEMORY_MODEL_VERSION,
    DEFAULT_UNKNOWN_WORKLOAD_MEMORY_RESERVATION_BYTES,
)
from .building_storage_admission import (
    DEFAULT_BUILDING_ATTEMPT_STORAGE_MAX_BYTES,
    DEFAULT_BUILDING_BLOCK_CACHE_MAX_BYTES,
    DEFAULT_BUILDING_STORAGE_RESERVE_BYTES,
    BuildingStorageAdmissionError,
    building_storage_admission,
)
from .building_identity import (
    calibration_generation_from_manifest,
    calibration_generation_manifest_path,
    canonical_json as canonical_building_json,
    selected_calibration_identity,
    selected_building_block_cache_identity,
    selected_building_identity,
)
from .models import (
    COMPATIBILITY_CONTRACT_METRIC,
    STREAM_READER_FEATURES_METRIC,
    JobStatus,
    MapJob,
    SourceRegion,
)
from .monitoring import MapMonitoringStore
from .preview import render_boundary_preview
from .reuse import (
    MAP_BLOCK_SIZE_METERS,
    MapReuseKeys,
    MapBlock,
    SubsetReuseUnavailable,
    aligned_processing_bounds,
    block_from_pack_path,
    child_pack_path,
    required_blocks,
    reuse_keys,
    expanded_building_source_bounds,
)
from .source_cache import SourceCache, SourceCacheError, SourceCacheStorageError
from .sources import SourceResolutionError


@dataclass(frozen=True)
class PipelinePaths:
    repo_root: Path
    work_root: Path
    pack_root: Path

    @property
    def osm_extract_root(self) -> Path:
        return self.repo_root / "tools" / "OSM_Extract"

    @property
    def building_cache_root(self) -> Path:
        return self.work_root.parent / "building-cache"


@dataclass(frozen=True)
class MapBuildResult:
    map_id: str
    legacy_archive_path: Path
    artifacts: list[ArtifactRecord]
    artifact_metrics: dict[str, Any] | None = None
    build_cache_key: str | None = None
    build_cache_aliases: list[str] | None = None
    build_identity_derivation: dict[str, Any] | None = None
    build_compatibility_key: str | None = None

    def __iter__(self):
        yield self.map_id
        yield self.legacy_archive_path


class _TaskLeaseHeartbeat:
    """Refresh one durable child lease while its command runs."""

    def __init__(
        self,
        store: BuildingTaskStore,
        *,
        task_id: str,
        worker_id: str,
        lease_token: str,
        lease_seconds: float,
        interval_seconds: float = 30.0,
    ) -> None:
        self._store = store
        self._task_id = task_id
        self._worker_id = worker_id
        self._lease_token = lease_token
        self._lease_seconds = lease_seconds
        self._interval_seconds = interval_seconds
        self._stop = threading.Event()
        self._lost = threading.Event()
        self._last_confirmed_monotonic = time.monotonic()
        self._thread = threading.Thread(
            target=self._run,
            name=f"building-task-heartbeat-{task_id[:12]}",
            daemon=True,
        )

    def start(self) -> None:
        self._thread.start()

    @property
    def lost(self) -> bool:
        return self._lost.is_set()

    def stop(self) -> None:
        self._stop.set()
        if self._thread.is_alive():
            self._thread.join(timeout=max(self._interval_seconds, 1.0) + 1.0)

    def _run(self) -> None:
        retry_delay = self._interval_seconds
        safety_margin = max(
            0.01,
            min(self._interval_seconds, self._lease_seconds / 4.0),
        )
        while not self._stop.wait(retry_delay):
            try:
                self._store.heartbeat(
                    self._task_id,
                    worker_id=self._worker_id,
                    lease_token=self._lease_token,
                    lease_seconds=self._lease_seconds,
                )
            except StaleLeaseError:
                self._lost.set()
                return
            except Exception:
                remaining = (
                    self._last_confirmed_monotonic
                    + self._lease_seconds
                    - time.monotonic()
                )
                if remaining <= safety_margin:
                    # Stop the process tree before the durable reservation can
                    # expire and become reusable by another worker.
                    self._lost.set()
                    return
                retry_delay = max(
                    0.01,
                    min(self._interval_seconds, remaining / 2.0),
                )
                continue
            self._last_confirmed_monotonic = time.monotonic()
            retry_delay = self._interval_seconds


class _ParentPhaseLeaseHeartbeat:
    """Refresh a fenced parent-phase reservation during heavy subprocesses."""

    def __init__(
        self,
        store: BuildingTaskStore,
        *,
        parent_job_id: str,
        phase: str,
        worker_id: str,
        lease_token: str,
        lease_seconds: float,
        interval_seconds: float = 30.0,
    ) -> None:
        self._store = store
        self._parent_job_id = parent_job_id
        self._phase = phase
        self._worker_id = worker_id
        self._lease_token = lease_token
        self._lease_seconds = lease_seconds
        self._interval_seconds = interval_seconds
        self._stop = threading.Event()
        self._lost = threading.Event()
        self._thread = threading.Thread(
            target=self._run,
            name=f"building-parent-heartbeat-{phase}-{parent_job_id[:8]}",
            daemon=True,
        )

    @property
    def lost(self) -> bool:
        return self._lost.is_set()

    def start(self) -> None:
        self._thread.start()

    def stop(self) -> None:
        self._stop.set()
        if self._thread.is_alive():
            self._thread.join(timeout=max(self._interval_seconds, 1.0) + 1.0)

    def _run(self) -> None:
        while not self._stop.wait(self._interval_seconds):
            try:
                self._store.heartbeat_parent_phase_reservation(
                    parent_job_id=self._parent_job_id,
                    phase=self._phase,
                    worker_id=self._worker_id,
                    lease_token=self._lease_token,
                    lease_seconds=self._lease_seconds,
                )
            except Exception:
                # The caller's cancellation predicate observes this event and
                # stops the subprocess. A later final heartbeat/release is
                # still fenced by the original token.
                self._lost.set()
                return


@dataclass(frozen=True)
class CommandExecutionPolicy:
    name: str
    wall_timeout_seconds: float
    idle_timeout_seconds: float | None
    max_captured_output_bytes: int
    max_progress_record_bytes: int
    termination_grace_seconds: float

    def __post_init__(self) -> None:
        if not re.fullmatch(r"[a-z][a-z0-9_]{0,63}", self.name):
            raise ValueError("command policy name is invalid")
        for field_name in ("wall_timeout_seconds", "termination_grace_seconds"):
            value = getattr(self, field_name)
            if (
                isinstance(value, bool)
                or not isinstance(value, (int, float))
                or not math.isfinite(float(value))
                or value <= 0
            ):
                raise ValueError(f"{field_name} must be a positive finite number")
        if self.idle_timeout_seconds is not None and (
            isinstance(self.idle_timeout_seconds, bool)
            or not isinstance(self.idle_timeout_seconds, (int, float))
            or not math.isfinite(float(self.idle_timeout_seconds))
            or self.idle_timeout_seconds <= 0
        ):
            raise ValueError("idle_timeout_seconds must be a positive finite number")
        for field_name in (
            "max_captured_output_bytes",
            "max_progress_record_bytes",
        ):
            value = getattr(self, field_name)
            if isinstance(value, bool) or not isinstance(value, int) or value <= 0:
                raise ValueError(f"{field_name} must be a positive integer")


SOURCE_INDEX_COMMAND_POLICY = CommandExecutionPolicy(
    name="source_index",
    wall_timeout_seconds=6 * 60 * 60,
    idle_timeout_seconds=None,
    max_captured_output_bytes=1024 * 1024,
    max_progress_record_bytes=64 * 1024,
    termination_grace_seconds=5,
)
GENERIC_EXTRACTION_COMMAND_POLICY = CommandExecutionPolicy(
    name="generic_extraction",
    wall_timeout_seconds=6 * 60 * 60,
    idle_timeout_seconds=None,
    max_captured_output_bytes=1024 * 1024,
    max_progress_record_bytes=64 * 1024,
    termination_grace_seconds=5,
)
BUILDING_PREPROCESSING_COMMAND_POLICY = CommandExecutionPolicy(
    name="building_preprocessing",
    wall_timeout_seconds=30 * 60,
    idle_timeout_seconds=None,
    max_captured_output_bytes=512 * 1024,
    max_progress_record_bytes=64 * 1024,
    termination_grace_seconds=5,
)
BUILDING_CALIBRATION_COMMAND_POLICY = CommandExecutionPolicy(
    name="building_calibration",
    wall_timeout_seconds=6 * 60 * 60,
    idle_timeout_seconds=None,
    max_captured_output_bytes=512 * 1024,
    max_progress_record_bytes=64 * 1024,
    termination_grace_seconds=5,
)
CONVERSION_COMMAND_POLICY = CommandExecutionPolicy(
    name="conversion",
    wall_timeout_seconds=6 * 60 * 60,
    idle_timeout_seconds=None,
    max_captured_output_bytes=1024 * 1024,
    max_progress_record_bytes=64 * 1024,
    termination_grace_seconds=5,
)
PACKAGING_COMMAND_POLICY = CommandExecutionPolicy(
    name="packaging",
    wall_timeout_seconds=6 * 60 * 60,
    idle_timeout_seconds=None,
    max_captured_output_bytes=1024 * 1024,
    max_progress_record_bytes=64 * 1024,
    termination_grace_seconds=5,
)
VERIFICATION_COMMAND_POLICY = CommandExecutionPolicy(
    name="verification",
    wall_timeout_seconds=10 * 60,
    idle_timeout_seconds=None,
    max_captured_output_bytes=256 * 1024,
    max_progress_record_bytes=64 * 1024,
    termination_grace_seconds=5,
)


class CommandExecutionTimeout(TimeoutError):
    def __init__(
        self,
        code: str,
        message: str,
        *,
        output: str = "",
    ) -> None:
        super().__init__(message)
        self.code = code
        self.output = output
        self.command_metrics: dict[str, Any] = {}


class CommandExecutionCancelled(RuntimeError):
    code = "command_cancelled"

    def __init__(self, message: str, *, output: str = "") -> None:
        super().__init__(message)
        self.output = output
        self.command_metrics: dict[str, Any] = {}


class _BoundedCommandOutput:
    """Retain a byte-bounded diagnostic head and tail."""

    _MAX_HEAD_BYTES = 64 * 1024

    def __init__(self, limit: int) -> None:
        self.limit = limit
        self.total_bytes = 0
        self._buffer = bytearray()
        self._head = bytearray()
        self._tail = bytearray()
        self._truncated = False
        self._head_limit = min(self._MAX_HEAD_BYTES, limit // 2)
        self._tail_limit = limit - self._head_limit

    def append(self, chunk: bytes) -> None:
        if not chunk:
            return
        self.total_bytes += len(chunk)
        if not self._truncated and len(self._buffer) + len(chunk) <= self.limit:
            self._buffer.extend(chunk)
            return
        if not self._truncated:
            combined = bytes(self._buffer) + chunk
            self._head.extend(combined[: self._head_limit])
            if self._tail_limit:
                self._tail.extend(combined[-self._tail_limit :])
            self._buffer.clear()
            self._truncated = True
            return
        if self._tail_limit:
            self._tail.extend(chunk)
            excess = len(self._tail) - self._tail_limit
            if excess > 0:
                del self._tail[:excess]

    @property
    def retained_bytes(self) -> int:
        if not self._truncated:
            return len(self._buffer)
        return len(self._head) + len(self._tail)

    @property
    def truncated_bytes(self) -> int:
        return max(0, self.total_bytes - self.retained_bytes)

    def text(self) -> str:
        if not self._truncated:
            return bytes(self._buffer).decode("utf-8", errors="replace")
        marker = f"\n...[{self.truncated_bytes} output bytes truncated]...\n"
        return (
            bytes(self._head).decode("utf-8", errors="replace")
            + marker
            + bytes(self._tail).decode("utf-8", errors="replace")
        )


class _ProgressRecordFramer:
    """Decode incrementally and emit bounded LF/CR/CRLF records."""

    def __init__(self, callback, max_record_bytes: int) -> None:
        self._callback = callback
        self._max_record_bytes = max_record_bytes
        self._decoder = codecs.getincrementaldecoder("utf-8")(errors="replace")
        self._record = bytearray()
        self._record_truncated_bytes = 0
        self._skip_leading_lf = False
        self.truncated_bytes = 0
        self.truncated_records = 0

    def feed(self, chunk: bytes) -> None:
        self._feed_text(self._decoder.decode(chunk))

    def finish(self) -> None:
        self._feed_text(self._decoder.decode(b"", final=True))
        if self._record or self._record_truncated_bytes:
            self._emit(delimited=False)

    def disable_callback(self) -> None:
        self._callback = None

    def _feed_text(self, text: str) -> None:
        if not text:
            return
        if self._skip_leading_lf:
            if text.startswith("\n"):
                text = text[1:]
            self._skip_leading_lf = False
            if not text:
                return
        position = 0
        for match in re.finditer(r"\r\n|\r|\n", text):
            self._append(text[position : match.start()])
            delimiter = match.group(0)
            self._emit(delimited=True)
            position = match.end()
            if delimiter == "\r" and position == len(text):
                self._skip_leading_lf = True
        self._append(text[position:])

    def _append(self, value: str) -> None:
        if not value:
            return
        encoded = value.encode("utf-8")
        remaining = self._max_record_bytes - len(self._record)
        retained_bytes = 0
        if remaining > 0:
            retained = encoded[:remaining]
            retained_text = retained.decode("utf-8", errors="ignore")
            retained_encoded = retained_text.encode("utf-8")
            retained_bytes = len(retained_encoded)
            self._record.extend(retained_encoded)
        dropped = len(encoded) - retained_bytes
        if dropped > 0:
            self._record_truncated_bytes += dropped

    def _emit(self, *, delimited: bool) -> None:
        record = bytes(self._record).decode("utf-8", errors="replace")
        if self._record_truncated_bytes:
            record += (
                f"...[{self._record_truncated_bytes} progress bytes truncated]"
            )
            self.truncated_bytes += self._record_truncated_bytes
            self.truncated_records += 1
        if delimited:
            record += "\n"
        self._record.clear()
        self._record_truncated_bytes = 0
        if self._callback is not None:
            self._callback(record)


class CommandRunner:
    _OOM_EVENT_KEYS = frozenset({"oom", "oom_kill", "oom_group_kill"})

    def __init__(
        self,
        *,
        proc_root: str | Path = "/proc",
        cgroup_root: str | Path = "/sys/fs/cgroup",
        memory_events_path: str | Path | None = None,
        metrics_history_limit: int = 128,
    ) -> None:
        if (
            isinstance(metrics_history_limit, bool)
            or not isinstance(metrics_history_limit, int)
            or metrics_history_limit <= 0
        ):
            raise ValueError("command metrics history limit must be positive")
        self._proc_root = Path(proc_root)
        self._memory_events_path = (
            Path(memory_events_path)
            if memory_events_path is not None
            else self._resolve_memory_events_path(
                self._proc_root, Path(cgroup_root)
            )
        )
        self._metrics_history_limit = metrics_history_limit
        self._metrics_lock = threading.Lock()
        self.last_execution_metrics: dict[str, Any] = {}
        self.execution_metrics_history: list[dict[str, Any]] = []
        self.execution_metrics_sequence = 0

    @staticmethod
    def _resolve_memory_events_path(proc_root: Path, cgroup_root: Path) -> Path:
        try:
            lines = (proc_root / "self" / "cgroup").read_text(
                encoding="ascii"
            ).splitlines()
        except (OSError, UnicodeError):
            lines = []
        for line in lines:
            try:
                hierarchy, controllers, relative = line.split(":", 2)
            except ValueError:
                continue
            if hierarchy != "0" or controllers:
                continue
            candidate = (
                cgroup_root
                / relative.strip().lstrip("/")
                / "memory.events"
            )
            if candidate.is_file():
                return candidate
        return cgroup_root / "memory.events"

    def _resident_bytes(self, process_id: int) -> int | None:
        try:
            status = (self._proc_root / str(process_id) / "status").read_text(
                encoding="ascii"
            )
        except (OSError, UnicodeError):
            return None
        resident_bytes = None
        high_water_bytes = None
        for line in status.splitlines():
            field, separator, value = line.partition(":")
            if not separator or field not in {"VmHWM", "VmRSS"}:
                continue
            parts = value.split()
            if not parts or not parts[0].isdigit():
                continue
            parsed = int(parts[0]) * 1024
            if field == "VmRSS":
                resident_bytes = parsed
            else:
                high_water_bytes = parsed
        return resident_bytes if resident_bytes is not None else high_water_bytes

    def _process_group_resident_bytes(self, process_group_id: int) -> int | None:
        """Return current RSS for the launched process group and descendants."""

        try:
            process_paths = tuple(self._proc_root.iterdir())
        except OSError:
            return None
        processes: dict[int, tuple[int, int]] = {}
        for process_path in process_paths:
            if not process_path.name.isdigit():
                continue
            try:
                process_id = int(process_path.name)
                raw = (process_path / "stat").read_text(encoding="ascii")
                fields = raw[raw.rfind(")") + 2 :].split()
                parent_id = int(fields[1])
                group_id = int(fields[2])
            except (IndexError, OSError, UnicodeError, ValueError):
                continue
            processes[process_id] = (parent_id, group_id)
        included = {
            process_id
            for process_id, (_parent_id, group_id) in processes.items()
            if group_id == process_group_id
        }
        included.add(process_group_id)
        while True:
            descendants = {
                process_id
                for process_id, (parent_id, _group_id) in processes.items()
                if parent_id in included
            }
            expanded = included | descendants
            if expanded == included:
                break
            included = expanded
        total = 0
        measured = False
        for process_id in included:
            resident = self._resident_bytes(process_id)
            if resident is None:
                continue
            total += resident
            measured = True
        return total if measured else None

    def _read_memory_events(self) -> dict[str, int] | None:
        try:
            lines = self._memory_events_path.read_text(
                encoding="ascii"
            ).splitlines()
        except (OSError, UnicodeError):
            return None
        events: dict[str, int] = {}
        for line in lines:
            parts = line.split()
            if len(parts) != 2:
                return None
            try:
                value = int(parts[1])
            except ValueError:
                return None
            if value < 0:
                return None
            events[parts[0]] = value
        return events or None

    @staticmethod
    def _memory_event_delta(
        before: dict[str, int] | None,
        after: dict[str, int] | None,
    ) -> dict[str, int] | None:
        if before is None or after is None:
            return None
        delta = {
            key: after[key] - before[key]
            for key in sorted(before.keys() & after.keys())
            if after[key] >= before[key]
        }
        return delta or None

    @classmethod
    def _oom_event_incremented(cls, delta: Mapping[str, Any] | None) -> bool:
        return bool(
            isinstance(delta, Mapping)
            and any(
                isinstance(delta.get(key), int)
                and not isinstance(delta.get(key), bool)
                and delta[key] > 0
                for key in cls._OOM_EVENT_KEYS
            )
        )

    def _clear_last_execution_metrics(self) -> None:
        with self._metrics_lock:
            self.last_execution_metrics = {}

    def _record_execution_metrics(
        self,
        metrics: Mapping[str, Any],
        args: Iterable[str],
    ) -> dict[str, Any]:
        executable = next(iter(args), "")
        executable = Path(executable).name[:128] if executable else "unknown"
        with self._metrics_lock:
            self.execution_metrics_sequence += 1
            record = {
                "sequence": self.execution_metrics_sequence,
                "executable": executable,
                **deepcopy(dict(metrics)),
            }
            self.last_execution_metrics = deepcopy(record)
            self.execution_metrics_history.append(record)
            if len(self.execution_metrics_history) > self._metrics_history_limit:
                del self.execution_metrics_history[
                    : len(self.execution_metrics_history)
                    - self._metrics_history_limit
                ]
            return deepcopy(record)

    def execution_metrics_cursor(self) -> int:
        with self._metrics_lock:
            return self.execution_metrics_sequence

    def execution_metrics_since(self, cursor: int) -> tuple[dict[str, Any], ...]:
        if isinstance(cursor, bool) or not isinstance(cursor, int) or cursor < 0:
            return ()
        with self._metrics_lock:
            return tuple(
                deepcopy(record)
                for record in self.execution_metrics_history
                if record["sequence"] > cursor
            )

    def run(
        self,
        args: list[str],
        *,
        policy: CommandExecutionPolicy,
        cwd: Path | None = None,
        cancellation_check=None,
    ) -> str:
        return self.run_streaming(
            args,
            policy=policy,
            cwd=cwd,
            cancellation_check=cancellation_check,
        )

    def run_streaming(
        self,
        args: list[str],
        *,
        policy: CommandExecutionPolicy,
        cwd: Path | None = None,
        on_output=None,
        cancellation_check=None,
    ) -> str:
        if not isinstance(policy, CommandExecutionPolicy):
            raise TypeError("command execution requires a named policy")
        self._clear_last_execution_metrics()
        started = time.monotonic()
        memory_events_before = self._read_memory_events()
        process = subprocess.Popen(
            args,
            cwd=cwd,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            bufsize=0,
            start_new_session=True,
        )
        captured = _BoundedCommandOutput(policy.max_captured_output_bytes)
        framer = _ProgressRecordFramer(
            on_output,
            policy.max_progress_record_bytes,
        )
        stdout_open = True
        peak_resident_bytes = self._process_group_resident_bytes(process.pid)
        memory_events_delta = None
        last_output_at = started
        maximum_idle_seconds = 0.0
        return_code: int | None = None
        termination_reason = "completed"
        pending_failure: BaseException | None = None

        assert process.stdout is not None
        descriptor = process.stdout.fileno()

        def drain_once(timeout_seconds: float) -> bool:
            nonlocal stdout_open, last_output_at
            if not stdout_open:
                if timeout_seconds > 0:
                    time.sleep(timeout_seconds)
                return False
            readable, _, _ = select.select(
                [descriptor],
                [],
                [],
                max(0.0, timeout_seconds),
            )
            if not readable:
                return False
            chunk = os.read(descriptor, 64 * 1024)
            if not chunk:
                stdout_open = False
                return False
            captured.append(chunk)
            last_output_at = time.monotonic()
            framer.feed(chunk)
            return True

        def signal_group(signal_number: int) -> None:
            try:
                os.killpg(process.pid, signal_number)
            except ProcessLookupError:
                pass

        def process_group_exists() -> bool:
            try:
                os.killpg(process.pid, 0)
            except ProcessLookupError:
                return False
            except PermissionError:
                return True
            return True

        def terminate_and_drain() -> None:
            nonlocal return_code
            signal_group(signal.SIGTERM)
            grace_deadline = time.monotonic() + policy.termination_grace_seconds
            while time.monotonic() < grace_deadline:
                process.poll()
                if not process_group_exists() and not stdout_open:
                    break
                drain_once(min(0.05, max(0.0, grace_deadline - time.monotonic())))
            if process_group_exists():
                signal_group(signal.SIGKILL)
            kill_deadline = time.monotonic() + policy.termination_grace_seconds
            while time.monotonic() < kill_deadline:
                process.poll()
                if process.returncode is not None and not stdout_open:
                    break
                drain_once(min(0.05, max(0.0, kill_deadline - time.monotonic())))
            if process.poll() is None:
                try:
                    return_code = process.wait(
                        timeout=policy.termination_grace_seconds
                    )
                except subprocess.TimeoutExpired:
                    signal_group(signal.SIGKILL)
                    return_code = process.wait()
            else:
                return_code = process.returncode

        try:
            while True:
                now = time.monotonic()
                resident_bytes = self._process_group_resident_bytes(process.pid)
                if resident_bytes is not None:
                    peak_resident_bytes = max(
                        peak_resident_bytes or 0, resident_bytes
                    )
                maximum_idle_seconds = max(
                    maximum_idle_seconds,
                    now - last_output_at,
                )
                if cancellation_check is not None and cancellation_check():
                    termination_reason = "cancelled"
                    pending_failure = CommandExecutionCancelled(
                        "preprocessing command was cancelled"
                    )
                    break
                if now - started >= policy.wall_timeout_seconds:
                    termination_reason = "wall_timeout"
                    pending_failure = CommandExecutionTimeout(
                        "command_wall_time_exceeded",
                        f"command exceeded {policy.name} wall-time policy",
                    )
                    break
                if (
                    policy.idle_timeout_seconds is not None
                    and now - last_output_at >= policy.idle_timeout_seconds
                ):
                    termination_reason = "idle_timeout"
                    pending_failure = CommandExecutionTimeout(
                        "command_idle_time_exceeded",
                        f"command exceeded {policy.name} idle-time policy",
                    )
                    break
                if not stdout_open:
                    if process.poll() is not None:
                        break
                    time.sleep(0.1)
                    continue
                next_deadline = started + policy.wall_timeout_seconds
                if policy.idle_timeout_seconds is not None:
                    next_deadline = min(
                        next_deadline,
                        last_output_at + policy.idle_timeout_seconds,
                    )
                poll_seconds = min(0.1, max(0.0, next_deadline - now))
                if not drain_once(poll_seconds) and process.poll() is not None:
                    drain_once(0)
            if pending_failure is not None:
                framer.disable_callback()
                terminate_and_drain()
            else:
                return_code = process.wait()
                if return_code != 0:
                    termination_reason = "exit_nonzero"
            framer.finish()
        except BaseException as exc:
            if pending_failure is None:
                pending_failure = exc
                termination_reason = "callback_error"
                framer.disable_callback()
                terminate_and_drain()
        finally:
            if process.stdout is not None:
                process.stdout.close()
            memory_events_delta = self._memory_event_delta(
                memory_events_before,
                self._read_memory_events(),
            )
            maximum_idle_seconds = max(
                maximum_idle_seconds,
                time.monotonic() - last_output_at,
            )
            metrics: dict[str, Any] = {
                "wallSeconds": round(time.monotonic() - started, 6),
                "maxIdleSeconds": round(maximum_idle_seconds, 6),
                "rawOutputBytes": captured.total_bytes,
                "retainedOutputBytes": captured.retained_bytes,
                "truncatedOutputBytes": captured.truncated_bytes,
                "outputTruncated": captured.truncated_bytes > 0,
                "truncatedProgressBytes": framer.truncated_bytes,
                "truncatedProgressRecords": framer.truncated_records,
                "terminationReason": termination_reason,
                "exitStatus": return_code,
                "policy": policy.name,
            }
            if peak_resident_bytes is not None:
                metrics["peakResidentBytes"] = peak_resident_bytes
            if memory_events_delta is not None:
                metrics["memoryEventsDelta"] = memory_events_delta
            recorded_metrics = self._record_execution_metrics(metrics, args)
        combined_output = captured.text()
        if pending_failure is not None:
            if hasattr(pending_failure, "output"):
                try:
                    pending_failure.output = combined_output
                except (AttributeError, TypeError):
                    pass
            if hasattr(pending_failure, "command_metrics"):
                try:
                    pending_failure.command_metrics = deepcopy(recorded_metrics)
                except (AttributeError, TypeError):
                    pass
            raise pending_failure
        if self._oom_event_incremented(memory_events_delta):
            failure = BuildingScopeError(
                "building_worker_oom",
                "worker cgroup reported an out-of-memory event during subprocess execution",
            )
            failure.output = combined_output
            failure.command_metrics = deepcopy(recorded_metrics)
            raise failure
        if return_code != 0:
            failure = subprocess.CalledProcessError(
                return_code,
                args,
                output=combined_output,
            )
            failure.command_metrics = deepcopy(recorded_metrics)
            failure.output_truncated_bytes = captured.truncated_bytes
            raise failure
        return combined_output.strip()


_MAP_PROGRESS_PATTERN = re.compile(r"MAP_PROGRESS:(\d+):(\d+)")
_LABEL_STATS_PREFIX = "LABEL_STATS:"
_BUILDING_STATS_PREFIX = "BUILDING_STATS:"
_POI_STATS_PREFIX = "POI_STATS:"
_BUILDING_SCOPE_PREFIX = "BUILDING_SCOPE:"
_BUILDING_COMPLEXITY_PREFIX = "BUILDING_COMPLEXITY:"
_BUILDING_BLOCK_CACHE_PREFIX = "BUILDING_BLOCK_CACHE:"
_BUILDING_FAILURE_PREFIX = "BUILDING_PREPROCESS_FAILURE:"
_GENERIC_GEOMETRY_FAILURE_PREFIX = "GENERIC_GEOMETRY_FAILURE:"
_POI_FAILURE_PREFIX = "POI_FAILURE:"
_PIPELINE_FAILURE_PREFIXES = (
    _BUILDING_FAILURE_PREFIX,
    _GENERIC_GEOMETRY_FAILURE_PREFIX,
    _POI_FAILURE_PREFIX,
)
_BUILDING_PREPROCESS_PROGRESS_PREFIX = "BUILDING_PREPROCESS_PROGRESS:"
_BUILDING_FAILURE_CODES = {
    "building_scope_exceeded",
    "building_object_limit_exceeded",
    "building_relation_incomplete",
    "building_calibration_unavailable",
    "building_block_cache_unavailable",
    "building_chunks_incomplete",
    "building_source_snapshot_changed",
    "building_source_shards_unavailable",
    "building_scope_policy_invalid",
    "building_workload_receipt_mismatch",
    "building_resource_admission",
    "building_chunk_execution_failed",
    "building_chunk_retry_exhausted",
    "building_chunk_wall_time_exceeded",
    "building_pathological_block",
    "building_storage_admission",
    "building_worker_oom",
    "building_artifact_too_large",
    "building_artifact_admission",
    "building_artifact_validation_failed",
    "generic_geometry_invalid",
    "generic_geometry_amplification_limit",
    "poi_artifact_validation_failed",
    "poi_artifact_too_large",
}
_BUILDING_FAILURE_MESSAGES = {
    "building_scope_exceeded": "selected building scope exceeds policy",
    "building_object_limit_exceeded": (
        "selected building closure exceeds the object limit"
    ),
    "building_relation_incomplete": "selected building relation closure is incomplete",
    "building_calibration_unavailable": "selected building calibration is unavailable",
    "building_block_cache_unavailable": "selected building block cache is unavailable",
    "building_chunks_incomplete": "selected building chunks are incomplete",
    "building_source_snapshot_changed": "selected building source snapshot changed",
    "building_source_shards_unavailable": "prepared source shards do not cover this map",
    "building_scope_policy_invalid": "selected building scope policy is invalid",
    "building_workload_receipt_mismatch": (
        "selected building workload receipt does not match the source closure"
    ),
    "building_resource_admission": (
        "selected building worker capacity cannot admit the next chunk"
    ),
    "building_chunk_execution_failed": "selected building chunk execution failed",
    "building_chunk_retry_exhausted": (
        "selected building chunk exhausted its internal retry budget"
    ),
    "building_chunk_wall_time_exceeded": "selected building chunk exceeded the hard wall-time policy",
    "building_pathological_block": "one selected building block exceeds a hard worker policy",
    "building_storage_admission": "selected building attempt exceeds storage capacity",
    "building_worker_oom": "selected building worker exhausted its memory cgroup",
    "building_artifact_too_large": "selected building artifact exceeds the format limit",
    "building_artifact_admission": (
        "selected building artifact exceeds pre-execution admission"
    ),
    "building_artifact_validation_failed": "selected building artifact failed final validation",
    "generic_geometry_invalid": "selected map geometry failed validation",
    "generic_geometry_amplification_limit": (
        "selected map geometry exceeds the decomposition limit"
    ),
    "poi_artifact_validation_failed": "offline POI data failed validation",
    "poi_artifact_too_large": "offline POI data exceeds the format limit",
}
_CHUNK_SPLIT_FAILURE_CODES = frozenset(
    {
        "building_object_limit_exceeded",
        "building_scope_exceeded",
        "building_chunk_wall_time_exceeded",
        "building_worker_oom",
        "generic_geometry_invalid",
    }
)
# Limits of one 4096 m output block (FMB record, point, feature and byte
# bounds). Splitting the chunk into smaller workloads cannot change a single
# block's content, so these are never split or retried: the producer already
# coalesces what it can losslessly before reporting one.
_SINGLE_BLOCK_LIMIT_FAILURE_CODES = frozenset(
    {"building_artifact_too_large", "poi_artifact_too_large"}
)
_PATHOLOGICAL_BLOCK_FAILURE_CODES = frozenset(
    {
        "building_object_limit_exceeded",
        "building_scope_exceeded",
        "building_chunk_wall_time_exceeded",
        "building_worker_oom",
    }
)
MAX_FINAL_ASSEMBLY_ARCHIVE_BYTES = 512 * 1024 * 1024
MAX_FINAL_ASSEMBLY_MANIFEST_BYTES = 16 * 1024 * 1024
MAX_FINAL_ASSEMBLY_FMB_BYTES = 2 * 1024 * 1024
MAX_FINAL_ASSEMBLY_FMD_BYTES = 16 * 1024 * 1024
_FINAL_ASSEMBLY_METADATA_PATHS = frozenset(
    {
        "manifest.json",
        "ATTRIBUTION.txt",
        "LICENSES/OpenStreetMap-ODbL.txt",
    }
)
_FINAL_ASSEMBLY_ELEVATION_NOTICE_PATH = "LICENSES/Elevation-Sources.txt"
CHUNK_TASK_LEASE_SECONDS = 120.0
PARENT_PHASE_LEASE_SECONDS = 120.0
SOURCE_PREPARATION_MEMORY_RESERVATION_BYTES = 5 * 1024 * 1024 * 1024
MAP_ASSEMBLY_MEMORY_RESERVATION_BYTES = 5 * 1024 * 1024 * 1024
_PARENT_PHASE_MEMORY_RESERVATION_BYTES = {
    "source_preparation": SOURCE_PREPARATION_MEMORY_RESERVATION_BYTES,
    "map_assembly": MAP_ASSEMBLY_MEMORY_RESERVATION_BYTES,
}
_TRANSIENT_CHUNK_FAILURE_CODES = frozenset(
    {"building_block_cache_unavailable"}
)


class BuildingChunkSplitRequired(BuildingScopeError):
    """Typed coordinator signal for a deterministic multi-block split."""

    def __init__(
        self,
        code: str,
        message: str,
        *,
        task_id: str,
        blocks: tuple[tuple[int, int], ...],
    ):
        super().__init__(code, message)
        self.task_id = task_id
        self.blocks = blocks


class BuildingChunkSchedulingYield(RuntimeError):
    """One task quantum completed and another public parent may now run."""


class BuildingChunkRetryExhausted(BuildingScopeError):
    """Terminal child failure with a bounded, durable causal identity."""

    def __init__(self, *, task_id: str, root_failure_code: str):
        super().__init__(
            "building_chunk_retry_exhausted",
            "building chunk exhausted its internal retry budget",
        )
        self.task_id = task_id
        self.root_failure_code = root_failure_code


class BuildingCacheRetryRequired(RuntimeError):
    """Canonical cache loss was durably converted back into pending work."""


def _safe_final_archive_path(value: Any) -> bool:
    if not isinstance(value, str) or not value or "\x00" in value:
        return False
    if value != value.replace("\\", "/") or value.startswith("/"):
        return False
    parts = value.split("/")
    return not any(
        part in {"", ".", ".."} or (index == 0 and ":" in part)
        for index, part in enumerate(parts)
    )


def _zip_entry_sha256(
    archive: zipfile.ZipFile,
    info: zipfile.ZipInfo,
) -> str:
    digest = hashlib.sha256()
    with archive.open(info, "r") as source:
        for chunk in iter(lambda: source.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def validate_final_assembly_artifact(
    archive_path: Path,
    artifacts: Iterable[ArtifactRecord],
    *,
    max_archive_bytes: int = MAX_FINAL_ASSEMBLY_ARCHIVE_BYTES,
) -> dict[str, Any]:
    """Validate a bounded, identity-complete map ZIP before publication."""

    if (
        isinstance(max_archive_bytes, bool)
        or not isinstance(max_archive_bytes, int)
        or max_archive_bytes <= 0
    ):
        raise ValueError("final map archive size limit must be positive")

    def invalid(message: str) -> None:
        raise BuildingScopeError("building_artifact_validation_failed", message)

    def too_large(message: str) -> None:
        raise BuildingScopeError("building_artifact_too_large", message)

    try:
        archive_bytes = archive_path.stat().st_size
    except OSError as exc:
        raise BuildingScopeError(
            "building_artifact_validation_failed",
            "final map archive is unavailable for validation",
        ) from exc
    if archive_bytes <= 0:
        invalid("final map archive is empty")
    if archive_bytes > max_archive_bytes:
        too_large("final map archive exceeds the assembly size limit")
    try:
        with zipfile.ZipFile(archive_path) as archive:
            entries = archive.infolist()
            if not entries:
                invalid("final map archive contains no files")
            entries_by_path: dict[str, zipfile.ZipInfo] = {}
            uncompressed_bytes = 0
            for info in entries:
                path = info.filename
                if (
                    not _safe_final_archive_path(path)
                    or info.is_dir()
                    or path in entries_by_path
                ):
                    invalid(
                        "final map archive contains an unsafe or duplicate path"
                    )
                if (
                    info.flag_bits & 0x1
                    or info.compress_type != zipfile.ZIP_STORED
                    or info.compress_size != info.file_size
                ):
                    invalid("final map archive entries must be unencrypted stored files")
                mode = (info.external_attr >> 16) & 0o177777
                if mode & 0o170000 not in {0, 0o100000}:
                    invalid("final map archive contains a non-regular entry")
                entries_by_path[path] = info
                uncompressed_bytes += info.file_size
                if uncompressed_bytes > max_archive_bytes:
                    too_large(
                        "final map archive expands beyond the assembly size limit"
                    )

            manifest_info = entries_by_path.get("manifest.json")
            if manifest_info is None or manifest_info.file_size <= 0:
                invalid("final map archive manifest is missing or empty")
            if manifest_info.file_size > MAX_FINAL_ASSEMBLY_MANIFEST_BYTES:
                invalid("final map archive manifest exceeds its size limit")
            if archive.testzip() is not None:
                invalid("final map archive contains a corrupt entry")
            manifest_bytes = archive.read(manifest_info)
            try:
                manifest = json.loads(manifest_bytes)
            except (UnicodeDecodeError, json.JSONDecodeError):
                invalid("final map archive manifest is not valid JSON")
            if (
                not isinstance(manifest, dict)
                or type(manifest.get("schemaVersion")) is not int
                or manifest["schemaVersion"] != 1
            ):
                invalid("final map archive manifest schema is unsupported")
            map_id = manifest.get("mapId")
            if not isinstance(map_id, str) or not map_id:
                invalid("final map archive manifest map identity is invalid")
            manifest_files = manifest.get("files")
            if not isinstance(manifest_files, list) or not manifest_files:
                invalid("final map archive manifest has no file identities")

            declared_files: dict[str, tuple[int, str]] = {}
            for record in manifest_files:
                if not isinstance(record, dict) or set(record) != {
                    "path",
                    "bytes",
                    "sha256",
                }:
                    invalid("final map archive manifest file record is invalid")
                path = record["path"]
                byte_count = record["bytes"]
                expected_sha256 = record["sha256"]
                if (
                    not isinstance(path, str)
                    or type(byte_count) is not int
                    or byte_count < 0
                    or not isinstance(expected_sha256, str)
                    or re.fullmatch(r"[0-9a-f]{64}", expected_sha256) is None
                ):
                    invalid("final map archive manifest file record is invalid")
                try:
                    validate_pack_path(path)
                except (UnicodeError, ValueError):
                    invalid("final map archive manifest contains an unsafe file path")
                if path.split("/")[1] != map_id or path in declared_files:
                    invalid(
                        "final map archive manifest contains a duplicate or mismatched file path"
                    )
                declared_files[path] = (byte_count, expected_sha256)

            fmb_paths = [
                path for path in declared_files if path.endswith(".fmb")
            ]
            if not fmb_paths:
                invalid("final map archive contains no FMB blocks")
            for path in fmb_paths:
                byte_count = declared_files[path][0]
                if byte_count <= 0:
                    invalid("final map archive contains an empty FMB block")
                if byte_count > MAX_FINAL_ASSEMBLY_FMB_BYTES:
                    too_large("final map archive contains an oversized FMB block")
            for path in declared_files:
                if path.endswith(".fmd"):
                    if path[:-4] + ".fmb" not in declared_files:
                        invalid("final map archive has building pages without a block")
                    if declared_files[path][0] > MAX_FINAL_ASSEMBLY_FMD_BYTES:
                        too_large("final map archive contains oversized building pages")

            preview_path: str | None = None
            preview_identity: tuple[int, str] | None = None
            preview = manifest.get("preview")
            if "preview" in manifest:
                if not isinstance(preview, dict):
                    invalid("final map archive preview identity is invalid")
                preview_path = preview.get("path")
                preview_bytes = preview.get("bytes")
                preview_sha256 = preview.get("sha256")
                if (
                    not _safe_final_archive_path(preview_path)
                    or preview_path in _FINAL_ASSEMBLY_METADATA_PATHS
                    or preview_path == _FINAL_ASSEMBLY_ELEVATION_NOTICE_PATH
                    or preview_path in declared_files
                    or type(preview_bytes) is not int
                    or preview_bytes <= 0
                    or not isinstance(preview_sha256, str)
                    or re.fullmatch(r"[0-9a-f]{64}", preview_sha256) is None
                ):
                    invalid("final map archive preview identity is invalid")
                preview_identity = (preview_bytes, preview_sha256)

            expected_paths = set(_FINAL_ASSEMBLY_METADATA_PATHS)
            expected_paths.update(declared_files)
            topography = manifest.get("topography")
            if "topography" in manifest:
                if (
                    not isinstance(topography, dict)
                    or not isinstance(topography.get("attributionSha256"), str)
                    or re.fullmatch(r"[0-9a-f]{64}", topography["attributionSha256"]) is None
                ):
                    invalid("final map archive topography attribution identity is invalid")
                expected_paths.add(_FINAL_ASSEMBLY_ELEVATION_NOTICE_PATH)
            if preview_path is not None:
                expected_paths.add(preview_path)
            if set(entries_by_path) != expected_paths:
                invalid(
                    "final map archive entries do not match the manifest identities"
                )

            if topography is not None:
                notice_info = entries_by_path[_FINAL_ASSEMBLY_ELEVATION_NOTICE_PATH]
                if (
                    notice_info.file_size <= 0
                    or _zip_entry_sha256(archive, notice_info)
                    != topography["attributionSha256"]
                ):
                    invalid("final map archive elevation source notice differs from manifest")

            for path, (byte_count, expected_sha256) in declared_files.items():
                info = entries_by_path[path]
                if (
                    info.file_size != byte_count
                    or _zip_entry_sha256(archive, info) != expected_sha256
                ):
                    invalid("final map archive file identity does not match")
            if preview_path is not None and preview_identity is not None:
                preview_info = entries_by_path[preview_path]
                if (
                    preview_info.file_size != preview_identity[0]
                    or _zip_entry_sha256(archive, preview_info)
                    != preview_identity[1]
                ):
                    invalid("final map archive preview identity does not match")
    except BuildingScopeError:
        raise
    except (EOFError, NotImplementedError, OSError, RuntimeError, zipfile.BadZipFile) as exc:
        raise BuildingScopeError(
            "building_artifact_validation_failed",
            "final map archive is not a valid ZIP",
        ) from exc
    archive_sha256 = sha256_file(archive_path)
    zip_records = [
        artifact
        for artifact in artifacts
        if artifact.format == ZIP_STORED_FORMAT
    ]
    if len(zip_records) != 1:
        raise BuildingScopeError(
            "building_artifact_validation_failed",
            "final map artifact set must contain exactly one ZIP receipt",
        )
    if zip_records:
        record = zip_records[0]
        if record.bytes != archive_bytes or record.sha256 != archive_sha256:
            raise BuildingScopeError(
                "building_artifact_validation_failed",
                "final map archive receipt does not match the published file",
            )
    return {
        "schemaVersion": 1,
        "archiveBytes": archive_bytes,
        "archiveSha256": archive_sha256,
        "maxArchiveBytes": max_archive_bytes,
        "zipReceiptValidated": bool(zip_records),
    }


def _coalesce_projected_rectangles(
    rectangles: list[list[int]] | tuple[tuple[int, int, int, int], ...],
) -> tuple[tuple[int, int, int, int], ...]:
    """Merge edge-compatible rectangles without changing their exact union."""
    current = tuple(sorted({tuple(rectangle) for rectangle in rectangles}))
    if any(
        len(rectangle) != 4
        or rectangle[2] <= rectangle[0]
        or rectangle[3] <= rectangle[1]
        for rectangle in current
    ):
        raise BuildingScopeError(
            "building_scope_policy_invalid",
            "source scope contains an invalid extraction rectangle",
        )

    def merge_axis(
        values: tuple[tuple[int, int, int, int], ...], *, horizontal: bool
    ) -> tuple[tuple[int, int, int, int], ...]:
        groups: dict[tuple[int, int], list[tuple[int, int]]] = {}
        for min_x, min_y, max_x, max_y in values:
            key = (min_y, max_y) if horizontal else (min_x, max_x)
            interval = (min_x, max_x) if horizontal else (min_y, max_y)
            groups.setdefault(key, []).append(interval)
        merged = []
        for key, intervals in sorted(groups.items()):
            start, end = sorted(intervals)[0]
            for next_start, next_end in sorted(intervals)[1:]:
                if next_start <= end:
                    end = max(end, next_end)
                    continue
                merged.append(
                    (start, key[0], end, key[1])
                    if horizontal
                    else (key[0], start, key[1], end)
                )
                start, end = next_start, next_end
            merged.append(
                (start, key[0], end, key[1])
                if horizontal
                else (key[0], start, key[1], end)
            )
        return tuple(sorted(merged))

    while True:
        merged = merge_axis(merge_axis(current, horizontal=True), horizontal=False)
        if merged == current:
            return current
        current = merged


def parse_map_progress(line: str) -> tuple[int, int] | None:
    match = _MAP_PROGRESS_PATTERN.search(line)
    if match is None:
        return None
    completed, total = int(match.group(1)), int(match.group(2))
    if total <= 0 or completed < 0 or completed > total:
        return None
    return completed, total


def parse_label_stats(line: str) -> dict[str, Any] | None:
    return _parse_structured_stats(line, _LABEL_STATS_PREFIX)


def parse_building_stats(line: str) -> dict[str, Any] | None:
    return _parse_structured_stats(line, _BUILDING_STATS_PREFIX)


def parse_poi_stats(line: str) -> dict[str, Any] | None:
    return _parse_structured_stats(line, _POI_STATS_PREFIX)


def parse_building_scope(line: str) -> dict[str, Any] | None:
    return _parse_structured_stats(line, _BUILDING_SCOPE_PREFIX)


def parse_building_complexity(line: str) -> dict[str, int] | None:
    value = _parse_structured_stats(line, _BUILDING_COMPLEXITY_PREFIX)
    fields = {
        "schemaVersion",
        "sourceCount",
        "outlineCount",
        "partCount",
        "explicitParentCount",
        "unresolvedPartCount",
        "containmentCandidateProduct",
        "polygonCount",
        "ringCount",
        "holeCount",
        "sourceVertexCount",
        "maximumVerticesPerObject",
        "preparationRejectedCount",
    }
    if (
        not isinstance(value, dict)
        or set(value) != fields
        or value.get("schemaVersion") != 1
        or any(
            isinstance(value[field], bool)
            or not isinstance(value[field], int)
            or value[field] < 0
            or value[field] > 9_000_000_000_000_000
            for field in fields - {"schemaVersion"}
        )
    ):
        return None
    return value


# Closed set of per-block FMB limits a producer limit failure may name. They
# mirror tools/OSM_Extract/scripts/map_format.py and the firmware reader.
_LIMIT_DIAGNOSTIC_SUBTYPES = frozenset(
    {
        "building_records",
        "building_points",
        "building_pages",
        "base_features",
        "block_bytes",
        "poi_records",
    }
)
_LIMIT_DIAGNOSTIC_MAXIMUM_VALUE = 2**31 - 1


def _bounded_diagnostic_int(value: Any, *, signed: bool = False) -> int | None:
    if isinstance(value, bool) or not isinstance(value, int):
        return None
    minimum = -_LIMIT_DIAGNOSTIC_MAXIMUM_VALUE - 1 if signed else 0
    if not minimum <= value <= _LIMIT_DIAGNOSTIC_MAXIMUM_VALUE:
        return None
    return value


def sanitize_limit_diagnostic(value: Any) -> dict[str, Any] | None:
    """Keep only the bounded, typed fields of a producer limit diagnostic.

    The result holds a closed-set subtype plus integers, so it is safe to put
    into job errors, task-attempt records and operator reports. Anything
    else the producer printed is dropped.
    """
    if not isinstance(value, dict):
        return None
    subtype = value.get("subtype")
    if subtype not in _LIMIT_DIAGNOSTIC_SUBTYPES:
        return None
    sanitized: dict[str, Any] = {"subtype": subtype}
    for key in ("measured", "limit", "measuredBeforeCoalescing"):
        number = _bounded_diagnostic_int(value.get(key))
        if number is not None:
            sanitized[key] = number
    block = value.get("block")
    if isinstance(block, list) and len(block) == 2:
        coordinates = [_bounded_diagnostic_int(item, signed=True) for item in block]
        if all(item is not None for item in coordinates):
            sanitized["block"] = coordinates
    return sanitized


def format_limit_diagnostic(diagnostic: dict[str, Any] | None) -> str | None:
    """Render a sanitized limit diagnostic as stable key=value text."""
    diagnostic = sanitize_limit_diagnostic(diagnostic)
    if diagnostic is None:
        return None
    parts = [f"limit={diagnostic['subtype']}"]
    if "measured" in diagnostic:
        parts.append(f"measured={diagnostic['measured']}")
    if "limit" in diagnostic:
        parts.append(f"maximum={diagnostic['limit']}")
    if "measuredBeforeCoalescing" in diagnostic:
        parts.append(
            f"measuredBeforeCoalescing={diagnostic['measuredBeforeCoalescing']}"
        )
    if "block" in diagnostic:
        parts.append(f"block={diagnostic['block'][0]},{diagnostic['block'][1]}")
    return "; ".join(parts)


def parse_building_failure(output: str) -> dict[str, Any] | None:
    for line in output.splitlines():
        for prefix in _PIPELINE_FAILURE_PREFIXES:
            marker = line.find(prefix)
            if marker < 0:
                continue
            payload = line[marker + len(prefix):].strip()
            if not payload or len(payload) > 16 * 1024:
                continue
            try:
                value = json.loads(payload)
            except (TypeError, ValueError):
                continue
            if (
                isinstance(value, dict)
                and value.get("code") in _BUILDING_FAILURE_CODES
                and isinstance(value.get("message"), str)
                and 0 < len(value["message"]) <= 1_024
            ):
                failure: dict[str, Any] = {
                    "code": value["code"],
                    "message": value["message"],
                }
                diagnostic = sanitize_limit_diagnostic(value.get("diagnostic"))
                if diagnostic is not None:
                    failure["diagnostic"] = diagnostic
                return failure
    return None


def parse_building_preprocess_progress(line: str) -> dict[str, Any] | None:
    value = _parse_structured_stats(line, _BUILDING_PREPROCESS_PROGRESS_PREFIX)
    if not isinstance(value, dict):
        return None
    unit = value.get("unit") or value.get("phase")
    completed = value.get("completed")
    total = value.get("total")
    indeterminate = value.get("indeterminate", False)
    if (
        not isinstance(unit, str)
        or not re.fullmatch(r"[a-z][a-z0-9_]{0,63}", unit)
        or not isinstance(indeterminate, bool)
        or isinstance(completed, bool)
        or not isinstance(completed, int)
        or completed < 0
    ):
        return None
    if total is None:
        if not indeterminate:
            return None
    elif (
        isinstance(total, bool)
        or not isinstance(total, int)
        or total <= 0
        or completed > total
    ):
        return None
    return {
        "unit": unit,
        "completed": completed if total is not None else None,
        "total": total,
        "indeterminate": indeterminate,
    }


def parse_building_block_cache(line: str) -> dict[str, Any] | None:
    value = _parse_structured_stats(line, _BUILDING_BLOCK_CACHE_PREFIX)
    if not isinstance(value, dict) or set(value) != {
        "schemaVersion",
        "cacheIdentitySha256",
        "requestedBlockCount",
        "initialHitCount",
        "initialMissCount",
        "workerCount",
    }:
        return None
    counts = tuple(
        value[key]
        for key in (
            "requestedBlockCount",
            "initialHitCount",
            "initialMissCount",
            "workerCount",
        )
    )
    if (
        value["schemaVersion"] != 1
        or not re.fullmatch(
            r"[0-9a-f]{64}", str(value["cacheIdentitySha256"])
        )
        or any(
            isinstance(item, bool) or not isinstance(item, int) or item < 0
            for item in counts
        )
        or value["requestedBlockCount"] <= 0
        or not 1 <= value["workerCount"] <= 16
        or value["initialHitCount"] + value["initialMissCount"]
        != value["requestedBlockCount"]
    ):
        return None
    return value


def safe_build_failure(job: MapJob, exc: Exception) -> tuple[str, str]:
    code = getattr(exc, "code", "map_build_failed")
    if isinstance(exc, SourceCacheError):
        return (
            "map source cache is unavailable; "
            f"jobId={job.job_id}; sourceRegionId={job.source_region.id}",
            "source_cache_unavailable",
        )
    if code not in _BUILDING_FAILURE_MESSAGES:
        return str(exc), code
    identifiers = [f"jobId={job.job_id}"]
    frozen = job.building_preprocessing_inputs
    if isinstance(frozen, dict):
        scope_sha256 = frozen.get("scopePlan", {}).get("scopePlanSha256")
        calibration_key = frozen.get("calibrationGeneration", {}).get(
            "calibrationKey"
        )
        source_sha256 = frozen.get("sourceSnapshotSha256")
        if isinstance(scope_sha256, str):
            identifiers.append(f"scopePlanSha256={scope_sha256}")
        if isinstance(calibration_key, str):
            identifiers.append(f"calibrationKey={calibration_key}")
        if isinstance(source_sha256, str):
            identifiers.append(f"sourceSnapshotSha256={source_sha256}")
    message = _BUILDING_FAILURE_MESSAGES[code]
    if isinstance(exc, BuildingChunkRetryExhausted):
        identifiers.extend(
            (
                f"taskId={exc.task_id}",
                f"rootFailureCode={exc.root_failure_code}",
            )
        )
    # Preserve the bounded, typed source diagnostic for relation failures.
    # This is intentionally limited to the relation code: other exception
    # strings may contain paths, command output, or untrusted data that should
    # not become part of the public job error. The extractor caps relation
    # member detail to eight IDs, and this final bound keeps the API response
    # stable even if a future producer changes that limit.
    if code == "building_relation_incomplete":
        detail = re.sub(r"\s+", " ", str(exc)).strip()
        if detail and detail != message:
            message += f"; detail={detail[:512]}"
    # A format-limit failure names the exact per-block bound that was hit:
    # subtype, block origin, measured value and limit. The sanitizer admits
    # only a closed-set subtype and integers, never producer text.
    if code in _SINGLE_BLOCK_LIMIT_FAILURE_CODES:
        detail = format_limit_diagnostic(getattr(exc, "diagnostic", None))
        if detail is not None:
            message += f"; {detail}"
    return f"{message}; {'; '.join(identifiers)}", code


def _parse_structured_stats(line: str, prefix: str) -> dict[str, Any] | None:
    marker = line.find(prefix)
    if marker < 0:
        return None
    payload = line[marker + len(prefix):].strip()
    if not payload or len(payload) > 256 * 1024:
        return None
    try:
        value = json.loads(payload)
    except (TypeError, ValueError):
        return None
    return value if isinstance(value, dict) else None


def _validate_integer_only_summary(value: Any) -> None:
    if isinstance(value, bool) or value is None or isinstance(value, float):
        raise ValueError("building preprocessing manifest summary is not integer-safe")
    if isinstance(value, (str, int)):
        return
    if isinstance(value, list):
        for item in value:
            _validate_integer_only_summary(item)
        return
    if isinstance(value, dict) and all(isinstance(key, str) for key in value):
        for item in value.values():
            _validate_integer_only_summary(item)
        return
    raise ValueError("building preprocessing manifest summary has an unsupported value")


class ProgressCoalescer:
    def __init__(self, *, min_interval_seconds: float = 2.0, min_fraction_delta: float = 0.01, clock=None):
        self.min_interval_seconds = min_interval_seconds
        self.min_fraction_delta = min_fraction_delta
        self.clock = clock or time.monotonic
        self.last_completed: int | None = None
        self.last_emitted_at: float | None = None

    def should_emit(self, completed: int, total: int) -> bool:
        now = self.clock()
        block_delta = max(1, math.ceil(total * self.min_fraction_delta))
        should_emit = (
            self.last_completed is None
            or completed >= total
            or completed - self.last_completed >= block_delta
            or self.last_emitted_at is None
            or now - self.last_emitted_at >= self.min_interval_seconds
        )
        if should_emit:
            self.last_completed = completed
            self.last_emitted_at = now
        return should_emit


class MapBuildPipeline:
    def __init__(
        self,
        paths: PipelinePaths,
        runner: CommandRunner | None = None,
        source_cache: SourceCache | None = None,
        *,
        artifact_store=None,
        map_signer=None,
        producer_build_sha256: str | None = None,
        producer_image_digest: str | None = None,
        source_preview_geometry_resolver: Callable[[SourceRegion], dict[str, Any] | None] | None = None,
        building_scope_mode: str = "shadow",
        building_block_workers: int = 4,
        building_task_store: BuildingTaskStore | None = None,
        topography_builder: Callable[..., tuple[dict[str, Any], Path]] | None = None,
        preparation_store=None,
        deployment_channel: str = "development",
        compatibility_contract: MapCompatibilityContract | None = None,
    ):
        self.paths = paths
        self.compatibility_contract = (
            compatibility_contract
            if compatibility_contract is not None
            else load_map_compatibility_contract()
        )
        self.runner = runner or CommandRunner()
        self.source_cache = source_cache or SourceCache(paths.repo_root)
        self.artifact_store = artifact_store
        self.map_signer = map_signer
        self.producer_build_sha256 = producer_build_sha256
        self.producer_image_digest = producer_image_digest
        self.source_preview_geometry_resolver = source_preview_geometry_resolver
        self.building_task_store = building_task_store
        self.topography_builder = topography_builder
        self.preparation_store = (
            preparation_store if preparation_store is not None
            else create_preparation_store_from_environment()
        )
        self.prepared_source_catalog = (
            PreparedSourceCatalog(self.preparation_store)
            if self.preparation_store is not None else None
        )
        self.source_preparation_mode = os.environ.get(
            "MAP_PLATFORM_SOURCE_PREPARATION_MODE", "demand"
        ).strip().lower()
        if self.source_preparation_mode not in {"demand", "prepared-only"}:
            raise ValueError("invalid source preparation mode")
        raw_prepared_snapshots = os.environ.get("MAP_PLATFORM_PREPARED_SOURCE_SNAPSHOTS", "")
        self.prepared_source_snapshots = frozenset(
            value.strip() for value in raw_prepared_snapshots.split(",") if value.strip()
        )
        if any(not re.fullmatch(r"[0-9a-f]{64}", value) for value in self.prepared_source_snapshots):
            raise ValueError("invalid prepared source snapshot allowlist")
        self.source_shard_mode = os.environ.get(
            "MAP_PLATFORM_SOURCE_SHARD_MODE", "disabled"
        ).strip().lower()
        if self.source_shard_mode not in {"disabled", "prepared-only", "prefer-prepared"}:
            raise ValueError("invalid source shard mode")
        if deployment_channel not in {"development", "production"}:
            raise ValueError("invalid map pipeline deployment channel")
        self.deployment_channel = deployment_channel
        self._active_task_command_metrics_cursor: int | None = None
        if building_scope_mode not in {
            "legacy",
            "shadow",
            "selected",
            "chunked_allowlist",
            "chunked",
        }:
            raise ValueError(
                "building scope mode must be legacy, shadow, or selected "
                "(chunked_allowlist or chunked are also supported)"
            )
        self.building_scope_mode = building_scope_mode
        if (
            isinstance(building_block_workers, bool)
            or not isinstance(building_block_workers, int)
            or not 1 <= building_block_workers <= 16
        ):
            raise ValueError("building block workers must be between 1 and 16")
        self.building_block_workers = building_block_workers
        if self.map_signer is not None and self.artifact_store is None:
            raise ValueError("map stream generation requires durable artifact storage")
        if self.map_signer is not None and not re.fullmatch(
            r"[0-9a-f]{64}",
            self.producer_build_sha256 or "",
        ):
            raise ValueError("map stream generation requires an immutable build identity")
        if self.map_signer is not None and not re.fullmatch(
            r"sha256:[0-9a-f]{64}",
            self.producer_image_digest or "",
        ):
            raise ValueError("map stream generation requires an immutable worker image digest")

    @contextmanager
    def _parent_phase_reservation(
        self,
        *,
        parent_job_id: str,
        phase: str,
        worker_id: str | None,
        worker_capability: Mapping[str, Any] | None,
        cancellation_check=None,
    ):
        """Hold one durable concurrency-one resource lease for a heavy phase."""

        if self.building_task_store is None or not worker_id:
            yield cancellation_check
            return
        estimated_peak_memory_bytes = _PARENT_PHASE_MEMORY_RESERVATION_BYTES.get(
            phase
        )
        if estimated_peak_memory_bytes is None:
            raise BuildingTaskStoreError("parent resource phase is invalid")
        reservation = self.building_task_store.acquire_parent_phase_reservation(
            parent_job_id=parent_job_id,
            phase=phase,
            worker_id=worker_id,
            worker_capability=worker_capability,
            lease_seconds=PARENT_PHASE_LEASE_SECONDS,
            estimated_peak_memory_bytes=estimated_peak_memory_bytes,
        )
        if reservation is None:
            raise BuildingChunkSchedulingYield()
        heartbeat = _ParentPhaseLeaseHeartbeat(
            self.building_task_store,
            parent_job_id=parent_job_id,
            phase=phase,
            worker_id=worker_id,
            lease_token=reservation.lease_token,
            lease_seconds=PARENT_PHASE_LEASE_SECONDS,
        )
        heartbeat.start()

        def phase_cancellation_requested() -> bool:
            return heartbeat.lost or bool(
                cancellation_check is not None and cancellation_check()
            )

        try:
            yield phase_cancellation_requested
        except BaseException:
            heartbeat.stop()
            try:
                self.building_task_store.release_parent_phase_reservation(
                    parent_job_id=parent_job_id,
                    phase=phase,
                    worker_id=worker_id,
                    lease_token=reservation.lease_token,
                )
            except Exception:
                # Preserve the phase failure. A stale/unavailable lease remains
                # fenced by its token and expires durably before reuse.
                pass
            raise
        else:
            heartbeat.stop()
            # A final heartbeat is the completion fence. If another worker
            # recovered this lease after expiry, its token cannot be released
            # or treated as successful by this worker.
            self.building_task_store.heartbeat_parent_phase_reservation(
                parent_job_id=parent_job_id,
                phase=phase,
                worker_id=worker_id,
                lease_token=reservation.lease_token,
                lease_seconds=PARENT_PHASE_LEASE_SECONDS,
            )
            self.building_task_store.release_parent_phase_reservation(
                parent_job_id=parent_job_id,
                phase=phase,
                worker_id=worker_id,
                lease_token=reservation.lease_token,
            )

    @staticmethod
    def _job_worker_capability(job: MapJob) -> Mapping[str, Any] | None:
        capability = getattr(job, "_worker_capability_snapshot", None)
        if capability is None:
            if job.worker_id is not None:
                raise BuildingTaskStoreError(
                    "claimed chunked job is missing its worker capability snapshot"
                )
            return None
        if not isinstance(capability, Mapping):
            raise BuildingTaskStoreError("worker capability snapshot is invalid")
        return capability

    def build(
        self,
        job: MapJob,
        on_status=None,
        on_progress=None,
        on_phase_progress=None,
        on_artifact_pending=None,
        artifact_publication_lease=None,
        cancellation_check=None,
    ) -> MapBuildResult:
        build_started_monotonic = time.monotonic()
        building_phase_timings: dict[str, float] = {}
        building_resource_metrics: dict[str, Any] = {}
        if self.uses_selected_preprocessing(job) and on_phase_progress is not None:
            external_phase_progress = on_phase_progress
            observability = getattr(job, "_building_observability", None)
            if observability is None:
                observability = {"attemptStartedMonotonic": build_started_monotonic}
                job._building_observability = observability

            def record_phase_progress(progress):
                if "firstProgressMilliseconds" not in observability:
                    attempt_started = observability.get(
                        "attemptStartedMonotonic", build_started_monotonic
                    )
                    observability["firstProgressMilliseconds"] = max(
                        0,
                        int(round((time.monotonic() - attempt_started) * 1_000)),
                    )
                if external_phase_progress is not None:
                    external_phase_progress(progress)

            on_phase_progress = record_phase_progress
        map_id = stable_map_id(job)
        job.map_id = map_id
        attempt_id = re.sub(r"[^a-zA-Z0-9_-]", "-", job.worker_id or f"attempt-{job.attempts}")
        job_dir = self.paths.work_root / job.job_id / attempt_id
        clipped_pbf = job_dir / "clipped.osm.pbf"
        geojson_prefix = job_dir / "features"
        raw_output_dir = job_dir / "raw-map"
        pack_root = job_dir / "pack"
        vectmap_output = pack_root / "VECTMAP" / map_id
        archive_path = job_dir / f"{map_id}.zip"
        building_block_cache_identity_path: Path | None = None
        format_version = renderer_format_version(job.request)
        # Admission rejects oversized target-5 coverage. Persisted jobs still
        # fail typed here, before extraction, in every building scope mode.
        nearby_blocks = (
            nearby_output_blocks(job) if renderer_includes_pois(format_version) else ()
        )
        processing_bounds = aligned_processing_bounds(
            job,
            complete_blocks=renderer_has_buildings(format_version),
            output_blocks=nearby_blocks,
        )
        scope_plan: ScopePlan | None = None
        scope_diagnostics: dict[str, Any] | None = None
        planned_scope_marker: dict[str, Any] | None = None
        selected_scope = False
        if renderer_has_buildings(format_version):
            calibration = load_building_calibration_window(
                self.paths.osm_extract_root / "conf" / "building_height_rules.yaml"
            )
            legacy_scope = legacy_building_scope_diagnostics(
                job,
                calibration_cell_size_meters=calibration.cell_size_meters,
                calibration_halo_cells=calibration.halo_cells,
            )
            if self.building_scope_mode != "legacy":
                try:
                    scope_plan = self._plan_selected_scope(job, calibration)
                    scope_diagnostics = {
                        "mode": self.building_scope_mode,
                        "scope": scope_plan.summary(),
                        "legacyScope": legacy_scope,
                    }
                except BuildingScopeError as exc:
                    if self.building_scope_mode == "selected":
                        raise
                    scope_diagnostics = {
                        "mode": "shadow",
                        "errorCode": exc.code,
                        "legacyScope": legacy_scope,
                    }
                    if exc.code == "building_scope_exceeded":
                        self._record_shadow_global_plan(
                            job,
                            calibration=calibration,
                            scope_diagnostics=scope_diagnostics,
                        )
            selected_scope = self.building_scope_mode == "selected"
            if selected_scope:
                if scope_plan is None:
                    raise BuildingScopeError(
                        "building_scope_policy_invalid",
                        "selected target-3 extraction requires a scope plan",
                    )
                source_bounds = scope_plan.source_bounds
                scope_summary = scope_plan.summary()
                planned_scope_marker = {
                    key: scope_summary[key]
                    for key in (
                        "scopePlanSha256",
                        "outputBlockCount",
                        "requestedApproximateAreaM2",
                        "outputAreaM2",
                        "sourceAreaM2",
                        "sourceToOutputAreaBasisPoints",
                        "calibrationCellCount",
                        "calibrationSampleCellCount",
                        "geometryBufferMeters",
                        "maxRelationObjectsPerJob",
                        "sourceBoundsE7",
                    )
                }
                print(
                    "BUILDING_SCOPE:"
                    + canonical_building_json(planned_scope_marker).decode("utf-8"),
                    flush=True,
                )
                self._emit_phase_progress(
                    on_phase_progress,
                    unit="scope_plan",
                    completed=1,
                    total=1,
                    total_blocks=len(scope_plan.output_blocks),
                    indeterminate=False,
                    estimator_evidence={"scope": planned_scope_marker},
                )
            else:
                source_bounds = expanded_building_source_bounds(
                    processing_bounds,
                    cell_size_meters=calibration.cell_size_meters,
                    halo_cells=calibration.halo_cells,
                )
        else:
            source_bounds = processing_bounds

        if job_dir.exists():
            shutil.rmtree(job_dir)
        job_dir.mkdir(parents=True)
        if scope_plan is not None:
            scope_plan_path = job_dir / "scope-plan.json"
            scope_plan.write(scope_plan_path)
        else:
            scope_plan_path = None

        if on_status and not selected_scope:
            on_status(JobStatus.RESOLVING_SOURCE)
        if selected_scope:
            cached_source = self._cached_source_for_job(job)
            source_pbf = cached_source.path
            source_snapshot_sha256 = cached_source.sha256
            extraction_source_sha256 = source_snapshot_sha256
            calibration_generation_execution: dict[str, Any] = {}
            (
                _,
                calibration_generation,
            ) = self._ensure_selected_calibration_generation(
                source_pbf,
                source_snapshot_sha256,
                scope_plan,
                temporary_parent=job_dir,
                **(
                    {"on_phase_progress": on_phase_progress}
                    if on_phase_progress is not None
                    else {}
                ),
                execution_sink=calibration_generation_execution,
                cancellation_check=cancellation_check,
            )
            if job.building_preprocessing_runtime is None:
                job.building_preprocessing_runtime = {
                    "calibrationGeneration": calibration_generation_execution
                }
            self._freeze_selected_inputs(
                job,
                source_snapshot_sha256=source_snapshot_sha256,
                scope_plan=scope_plan,
                calibration_generation=calibration_generation,
            )
            building_identity = selected_building_identity(
                source_snapshot_sha256=source_snapshot_sha256,
                rules_path=(
                    self.paths.osm_extract_root
                    / "conf"
                    / "building_height_rules.yaml"
                ),
                scope_plan=scope_plan,
                calibration_generation=calibration_generation,
            )
            block_cache_identity = selected_building_block_cache_identity(
                source_snapshot_sha256=source_snapshot_sha256,
                rules_path=(
                    self.paths.osm_extract_root
                    / "conf"
                    / "building_height_rules.yaml"
                ),
                scope_plan=scope_plan,
                calibration_generation=calibration_generation,
                allow_dense_buildings=self._allow_dense_buildings(job),
                building_pages=self._building_pages_enabled(job),
            )
            building_block_cache_identity_path = (
                job_dir / "building-block-cache-identity.json"
            )
            building_block_cache_identity_path.write_bytes(
                canonical_building_json(block_cache_identity) + b"\n"
            )
            if job.build_cache_key is not None or job.build_compatibility_key is not None:
                expected_build_keys = reuse_keys(
                    job,
                    producer_build_sha256=self.producer_build_sha256,
                    producer_image_digest=self.producer_image_digest,
                    source_snapshot_sha256=source_snapshot_sha256,
                    building_preprocessing_identity=building_identity,
                    topography_input_identity=getattr(job, "_topography_reuse_identity", None),
                )
                if (
                    expected_build_keys is None
                    or expected_build_keys.exact != job.build_cache_key
                    or expected_build_keys.compatibility
                    != job.build_compatibility_key
                ):
                    raise BuildingScopeError(
                        "building_source_snapshot_changed",
                        "selected building inputs changed after build identity reservation",
                    )
            scope_diagnostics["identity"] = building_identity
            scope_diagnostics["blockCacheIdentity"] = block_cache_identity
        else:
            if self.source_shard_mode != "disabled":
                cached_source = self._cached_source_for_job(job)
                source_pbf = cached_source.path
                extraction_source_sha256 = cached_source.sha256
            else:
                source_pbf = self._source_pbf_path(job)
                extraction_source_sha256 = None
            source_snapshot_sha256 = None
            building_identity = None
            calibration_generation = None
            if self.building_scope_mode == "shadow" and scope_plan is not None:
                shadow_execution: dict[str, Any] = {}
                shadow_measurement_started = time.perf_counter()
                try:
                    source_snapshot_sha256 = sha256_file(source_pbf)
                    (
                        _,
                        shadow_calibration_generation,
                    ) = self._ensure_selected_calibration_generation(
                        source_pbf,
                        source_snapshot_sha256,
                        scope_plan,
                        temporary_parent=job_dir,
                        execution_sink=shadow_execution,
                        on_phase_progress=on_phase_progress,
                        cancellation_check=cancellation_check,
                    )
                    shadow_dependency_started = time.perf_counter()
                    shadow_requirements = self._selected_dependency_metrics(
                        source_pbf,
                        source_snapshot_sha256,
                        scope_plan,
                        shadow_calibration_generation,
                        temporary_parent=job_dir,
                        on_phase_progress=on_phase_progress,
                        cancellation_check=cancellation_check,
                    )
                    shadow_requirements["dependencyValidationExecution"] = {
                        "durationSeconds": round(
                            time.perf_counter() - shadow_dependency_started, 6
                        )
                    }
                    shadow_requirements["calibrationGenerationExecution"] = (
                        shadow_execution
                    )
                    scope_diagnostics["shadowRequirements"] = shadow_requirements
                except (
                    BuildingScopeError,
                    SourceCacheError,
                    SubsetReuseUnavailable,
                    KeyError,
                    OSError,
                    RuntimeError,
                    TypeError,
                    ValueError,
                    subprocess.CalledProcessError,
                ) as exc:
                    if cancellation_check is not None and cancellation_check():
                        raise
                    scope_diagnostics["shadowMeasurementError"] = {
                        "code": getattr(
                            exc, "code", "building_shadow_measurement_unavailable"
                        )
                    }
                    if getattr(exc, "code", None) in {
                        "building_object_limit_exceeded",
                        "building_scope_exceeded",
                    }:
                        self._record_shadow_global_plan(
                            job,
                            calibration=calibration,
                            scope_diagnostics=scope_diagnostics,
                        )
                finally:
                    scope_diagnostics["shadowMeasurementExecution"] = {
                        "durationSeconds": round(
                            time.perf_counter() - shadow_measurement_started, 6
                        )
                    }
        if on_status and not selected_scope:
            on_status(JobStatus.EXTRACTING_PBF)
        source_extraction_started = time.perf_counter()
        source_extraction_metrics: dict[str, Any] | None = None
        try:
            if renderer_has_buildings(format_version):
                extract_kwargs = {"bounds": source_bounds, "force_bounds": True}
                if selected_scope:
                    extract_kwargs["scope_plan"] = scope_plan
                    extract_kwargs["source_snapshot_sha256"] = source_snapshot_sha256
                elif extraction_source_sha256 is not None:
                    extract_kwargs["source_snapshot_sha256"] = extraction_source_sha256
                if cancellation_check is not None:
                    extract_kwargs["cancellation_check"] = cancellation_check
                source_extraction_metrics = self._extract_pbf(
                    job,
                    source_pbf,
                    clipped_pbf,
                    **extract_kwargs,
                )
            else:
                extract_kwargs = {"bounds": source_bounds}
                if extraction_source_sha256 is not None:
                    extract_kwargs["source_snapshot_sha256"] = extraction_source_sha256
                if cancellation_check is not None:
                    extract_kwargs["cancellation_check"] = cancellation_check
                source_extraction_metrics = self._extract_pbf(
                    job,
                    source_pbf,
                    clipped_pbf,
                    **extract_kwargs,
                )
        except BuildingScopeError:
            raise
        except (OSError, subprocess.CalledProcessError) as exc:
            if not selected_scope:
                raise
            raise BuildingScopeError(
                "building_relation_incomplete",
                "selected building source extraction failed",
            ) from exc
        if selected_scope:
            source_extraction_seconds = (
                time.perf_counter() - source_extraction_started
            )
            building_phase_timings["sourceExtraction"] = source_extraction_seconds
            if isinstance(source_extraction_metrics, dict):
                source_extraction_metrics["durationSeconds"] = round(
                    source_extraction_seconds, 6
                )
                building_resource_metrics["sourceExtraction"] = (
                    source_extraction_metrics
                )
                if job.building_preprocessing_runtime is None:
                    job.building_preprocessing_runtime = {}
                job.building_preprocessing_runtime["resourceMetrics"] = deepcopy(
                    building_resource_metrics
                )
                print(
                    "BUILDING_SOURCE_EXTRACTION:"
                    + canonical_building_json(source_extraction_metrics).decode(
                        "utf-8"
                    ),
                    flush=True,
                )
        if on_status:
            on_status(JobStatus.CONVERTING_FEATURES)
        calibration_manifest = None
        source_index_manifest = None
        preprocessing_metrics = None
        relation_retries: list[dict[str, Any]] = []
        if selected_scope:
            assert scope_plan_path is not None
            assert source_snapshot_sha256 is not None
            preprocessing_started = time.perf_counter()
            (
                calibration_manifest,
                source_index_manifest,
                preprocessing_metrics,
            ) = self._prepare_selected_building_inputs(
                source_pbf,
                clipped_pbf,
                source_snapshot_sha256,
                scope_plan_path,
                job_dir,
                expected_calibration_generation=calibration_generation,
                cancellation_check=cancellation_check,
                **(
                    {"on_phase_progress": on_phase_progress}
                    if on_phase_progress is not None
                    else {}
                ),
            )
            building_phase_timings["preprocessing"] = (
                time.perf_counter() - preprocessing_started
            )
            source_index_evidence = (
                preprocessing_metrics.get("sourceIndex", {})
                if isinstance(preprocessing_metrics, dict)
                else {}
            )
            closure_evidence = (
                preprocessing_metrics.get("closure", {})
                if isinstance(preprocessing_metrics, dict)
                else {}
            )
            calibration_runtime = (
                (job.building_preprocessing_runtime or {}).get(
                    "calibrationGeneration", {}
                )
            )
            dependency_evidence = {
                "sourceBytes": preprocessing_metrics.get("sourceBytes", 0),
                "sourceIndex": {
                    key: source_index_evidence[key]
                    for key in (
                        "schemaVersion",
                        "algorithmVersion",
                        "nodeCount",
                        "wayCount",
                        "relationCount",
                        "relationMemberCount",
                    )
                    if key in source_index_evidence
                },
                "closure": {
                    key: closure_evidence[key]
                    for key in (
                        "candidateCount",
                        "relationCount",
                        "wayCount",
                        "nodeCount",
                        "calibrationCellCount",
                    )
                    if key in closure_evidence
                },
                "cacheOutcome": calibration_runtime.get(
                    "cacheOutcome", "unknown"
                ),
            }
            self._emit_phase_progress(
                on_phase_progress,
                unit="dependency_snapshot",
                completed=1,
                total=1,
                total_blocks=len(scope_plan.output_blocks),
                indeterminate=False,
                estimator_evidence={"dependencies": dependency_evidence},
            )
        conversion_started = time.perf_counter()
        while True:
            conversion_kwargs = {"bounds": source_bounds}
            if selected_scope:
                conversion_kwargs.update(
                    {
                        "source_index_manifest": source_index_manifest,
                        "scope_plan_path": scope_plan_path,
                        "relation_retry_count": len(relation_retries),
                    }
                )
                if selected_scope and job.building_preprocessing_mode in {
                    "chunked_allowlist",
                    "chunked",
                }:
                    conversion_kwargs["building_closure_plan_path"] = (
                        job_dir / "building-closure-plan.json"
                    )
            if cancellation_check is not None:
                conversion_kwargs["cancellation_check"] = cancellation_check
            try:
                self._convert_to_geojson(
                    job,
                    clipped_pbf,
                    geojson_prefix,
                    **conversion_kwargs,
                )
                break
            except subprocess.CalledProcessError as exc:
                output = "\n".join(
                    part
                    for part in (
                        getattr(exc, "stdout", None),
                        getattr(exc, "stderr", None),
                        getattr(exc, "output", None),
                    )
                    if isinstance(part, str)
                )
                failure = parse_building_failure(output)
                if not selected_scope:
                    raise
                if failure is None:
                    raise BuildingScopeError(
                        "building_relation_incomplete",
                        "selected building feature conversion failed",
                    ) from exc
                if failure["code"] != "building_relation_incomplete":
                    raise BuildingScopeError(
                        failure["code"],
                        failure["message"],
                        diagnostic=failure.get("diagnostic"),
                    ) from exc
                if (
                    scope_plan is None
                    or scope_plan_path is None
                    or source_snapshot_sha256 is None
                ):
                    raise BuildingScopeError(
                        "building_scope_policy_invalid",
                        "selected building retry scope is unavailable",
                    ) from exc
                policy = scope_plan.document["policy"]
                current_buffer = (
                    relation_retries[-1]["bufferMeters"]
                    if relation_retries
                    else policy["geometryBufferMeters"]
                )
                retry_buffers = (
                    policy["relationRetryBufferMeters"],
                    policy["maxGeometryBufferMeters"],
                )
                next_buffer = next(
                    (value for value in retry_buffers if value > current_buffer),
                    None,
                )
                if next_buffer is None:
                    raise BuildingScopeError(
                        "building_relation_incomplete",
                        "building relation closure remains incomplete after bounded retries",
                    ) from exc
                retry_started = time.monotonic()
                try:
                    attempt_scope_plan = plan_building_scope(
                        job,
                        calibration_cell_size_meters=calibration.cell_size_meters,
                        calibration_halo_cells=calibration.halo_cells,
                        calibration_minimum_samples=calibration.minimum_samples,
                        geometry_buffer_meters=next_buffer,
                    )
                except BuildingScopeError as planning_error:
                    raise BuildingScopeError(
                        "building_relation_incomplete",
                        "building relation closure cannot expand within source-scope limits",
                    ) from planning_error
                source_bounds = attempt_scope_plan.source_bounds
                retry_extract_kwargs = {
                    "bounds": source_bounds,
                    "force_bounds": True,
                    "scope_plan": attempt_scope_plan,
                    "source_snapshot_sha256": source_snapshot_sha256,
                }
                if cancellation_check is not None:
                    retry_extract_kwargs["cancellation_check"] = (
                        cancellation_check
                    )
                retry_extraction_metrics = self._extract_pbf(
                    job,
                    source_pbf,
                    clipped_pbf,
                    **retry_extract_kwargs,
                )
                attempt_scope_plan.write(scope_plan_path)
                (
                    calibration_manifest,
                    source_index_manifest,
                    attempt_preprocessing_metrics,
                ) = self._prepare_selected_building_inputs(
                    source_pbf,
                    clipped_pbf,
                    source_snapshot_sha256,
                    scope_plan_path,
                    job_dir,
                    expected_calibration_generation=calibration_generation,
                    cancellation_check=cancellation_check,
                    **(
                        {"on_phase_progress": on_phase_progress}
                        if on_phase_progress is not None
                        else {}
                    ),
                )
                if building_block_cache_identity_path is None:
                    raise BuildingScopeError(
                        "building_scope_policy_invalid",
                        "selected building block cache identity is unavailable",
                    )
                block_cache_identity = selected_building_block_cache_identity(
                    source_snapshot_sha256=source_snapshot_sha256,
                    rules_path=(
                        self.paths.osm_extract_root
                        / "conf"
                        / "building_height_rules.yaml"
                    ),
                    scope_plan=attempt_scope_plan,
                    calibration_generation=calibration_generation,
                    allow_dense_buildings=self._allow_dense_buildings(job),
                    building_pages=self._building_pages_enabled(job),
                )
                building_block_cache_identity_path.write_bytes(
                    canonical_building_json(block_cache_identity) + b"\n"
                )
                scope_diagnostics["blockCacheIdentity"] = block_cache_identity
                attempt_summary = attempt_scope_plan.summary()
                attempt_artifact_scope = {
                    "scopePlanSha256": attempt_scope_plan.sha256,
                    "sourceAreaM2": attempt_summary["sourceAreaM2"],
                    "sourceToOutputAreaBasisPoints": attempt_summary[
                        "sourceToOutputAreaBasisPoints"
                    ],
                    "geometryBufferMeters": next_buffer,
                    "sourceBoundsE7": attempt_summary["sourceBoundsE7"],
                    "closurePlanSha256": attempt_preprocessing_metrics.get(
                        "closure", {}
                    ).get("closurePlanSha256"),
                }
                if attempt_artifact_scope["closurePlanSha256"] is not None:
                    scope_diagnostics["attemptScope"] = attempt_artifact_scope
                    if job.build_cache_key is not None:
                        base_exact_key = (
                            job.build_cache_aliases[0]
                            if job.build_cache_aliases
                            else job.build_cache_key
                        )
                        job.build_cache_key = hashlib.sha256(
                            canonical_building_json(
                                {
                                    "baseExactKey": base_exact_key,
                                    "strategy": "bounded_relation_retry",
                                    "attemptScope": attempt_artifact_scope,
                                }
                            )
                        ).hexdigest()
                        job.build_cache_aliases = [base_exact_key]
                        job.build_identity_derivation = {
                            "baseExactKey": base_exact_key,
                            "strategy": "bounded_relation_retry",
                            "attemptScope": attempt_artifact_scope,
                        }
                retry_record = {
                    "attempt": len(relation_retries) + 1,
                    "bufferMeters": next_buffer,
                    "reasonCode": failure["code"],
                    "durationMilliseconds": max(
                        0, int(round((time.monotonic() - retry_started) * 1000))
                    ),
                    "attemptScopePlanSha256": attempt_scope_plan.sha256,
                    "sourceAreaM2": attempt_summary["sourceAreaM2"],
                    "sourceBoundsE7": attempt_summary["sourceBoundsE7"],
                }
                if isinstance(retry_extraction_metrics, dict):
                    retry_record["sourceExtraction"] = retry_extraction_metrics
                    building_resource_metrics.setdefault(
                        "relationRetryExtractions", []
                    ).append(retry_extraction_metrics)
                    if job.building_preprocessing_runtime is None:
                        job.building_preprocessing_runtime = {}
                    job.building_preprocessing_runtime[
                        "resourceMetrics"
                    ] = deepcopy(building_resource_metrics)
                if isinstance(attempt_preprocessing_metrics.get("closure"), dict):
                    retry_record["closure"] = attempt_preprocessing_metrics["closure"]
                relation_retries.append(retry_record)
        if selected_scope:
            building_phase_timings["conversion"] = (
                time.perf_counter() - conversion_started
            )
        feature_kwargs = {"bounds": processing_bounds, "on_progress": on_progress}
        if (
            renderer_has_buildings(format_version)
            and on_phase_progress is not None
        ):
            feature_kwargs["on_phase_progress"] = on_phase_progress
        if selected_scope:
            feature_kwargs.update(
                {
                    "scope_plan_path": scope_plan_path,
                    "source_index_manifest": source_index_manifest,
                    "calibration_manifest": calibration_manifest,
                    "calibration_source_sha256": source_snapshot_sha256,
                    "building_block_cache_identity_path": (
                        building_block_cache_identity_path
                    ),
                    "planned_scope_marker": planned_scope_marker,
                }
            )
        if cancellation_check is not None:
            feature_kwargs["cancellation_check"] = cancellation_check
        try:
            label_metrics = self._extract_features(
                job, geojson_prefix, raw_output_dir, **feature_kwargs
            )
        except subprocess.CalledProcessError as exc:
            if not selected_scope:
                raise
            output = "\n".join(
                value
                for value in (
                    getattr(exc, "stdout", None),
                    getattr(exc, "stderr", None),
                    getattr(exc, "output", None),
                )
                if isinstance(value, str)
            )
            failure = parse_building_failure(output)
            raise BuildingScopeError(
                failure["code"] if failure else "building_calibration_unavailable",
                failure["message"] if failure else "selected building encoding failed",
                diagnostic=failure.get("diagnostic") if failure else None,
            ) from exc
        if selected_scope:
            if planned_scope_marker is not None:
                label_metrics["buildingScope"] = planned_scope_marker
            script_phase_timings = label_metrics.pop(
                "buildingScriptPhaseTimings", {}
            )
            building_phase_timings.update(script_phase_timings)
            emitted_scope = label_metrics.get("buildingScope")
            if (
                not isinstance(emitted_scope, dict)
                or emitted_scope.get("scopePlanSha256") != scope_plan.sha256
                or emitted_scope.get("outputBlockCount")
                != len(scope_plan.output_blocks)
            ):
                raise BuildingScopeError(
                    "building_scope_policy_invalid",
                    "encoded building scope does not match the frozen scope plan",
                )
        if scope_diagnostics is not None:
            label_metrics["buildingPreprocessing"] = scope_diagnostics
        if preprocessing_metrics is not None:
            label_metrics.setdefault("buildingPreprocessing", {}).update(
                preprocessing_metrics
            )
            label_metrics["buildingPreprocessing"]["relationRetries"] = relation_retries
        if selected_scope:
            runtime_metrics = job.building_preprocessing_runtime or {}
            calibration_generation_execution = runtime_metrics.get(
                "calibrationGeneration"
            )
            if isinstance(calibration_generation_execution, dict):
                label_metrics.setdefault("buildingPreprocessing", {})[
                    "calibrationGenerationExecution"
                ] = deepcopy(calibration_generation_execution)
                duration = calibration_generation_execution.get(
                    "durationSeconds"
                )
                if (
                    isinstance(duration, (int, float))
                    and not isinstance(duration, bool)
                    and math.isfinite(float(duration))
                    and duration >= 0
                ):
                    building_phase_timings["calibrationGeneration"] = float(
                        duration
                    )
            preprocessing_observability = getattr(
                job, "_building_observability", {}
            )
            label_metrics["buildingPhaseTimings"] = {
                key: round(value, 6)
                for key, value in building_phase_timings.items()
            }
            label_metrics["buildingResourceMetrics"] = building_resource_metrics
            label_metrics["buildingObservability"] = {
                "firstProgressMilliseconds": preprocessing_observability.get(
                    "firstProgressMilliseconds", 0
                ),
                "cacheWaitMilliseconds": preprocessing_observability.get(
                    "cacheWaitMilliseconds", 0
                ),
                "retryMilliseconds": sum(
                    retry["durationMilliseconds"] for retry in relation_retries
                ),
            }
        if on_status:
            on_status(JobStatus.PACKAGING)
        self._stage_vectmap(raw_output_dir, vectmap_output)

        return self._package_map(
            job,
            pack_root,
            archive_path,
            artifact_publication_lease=artifact_publication_lease,
            on_artifact_pending=on_artifact_pending,
            build_metrics=label_metrics,
            on_phase_progress=on_phase_progress,
            cancellation_check=cancellation_check,
        )

    def build_chunked(
        self,
        job: MapJob,
        *,
        worker_id: str,
        worker_capability: Mapping[str, Any] | None = None,
        on_status=None,
        on_progress=None,
        on_phase_progress=None,
        on_artifact_pending=None,
        artifact_publication_lease=None,
        cancellation_check=None,
        max_tasks_per_run: int | None = None,
    ) -> MapBuildResult:
        """Run one parent map through the durable chunk coordinator.

        The parent remains the only public job and artifact.  Source-index and
        calibration preparation happen once, then the coordinator leases
        workload scans and bounded building chunks until every global block has
        a receipt.  Final packaging is deliberately delegated to the
        cache-only assembly path, which fails closed when a receipt is absent.
        """

        if not self.uses_chunked_preprocessing(job):
            raise BuildingScopeError(
                "building_scope_policy_invalid",
                "chunked execution is not enabled for this pipeline",
            )
        if self.building_task_store is None:
            raise BuildingTaskStoreError(
                "chunked execution requires the building task store"
            )
        if not worker_id:
            raise BuildingTaskStoreError("chunked execution requires a worker ID")
        if max_tasks_per_run is not None and (
            isinstance(max_tasks_per_run, bool)
            or not isinstance(max_tasks_per_run, int)
            or max_tasks_per_run <= 0
        ):
            raise BuildingTaskStoreError("chunk task quantum is invalid")

        calibration = load_building_calibration_window(
            self.paths.osm_extract_root / "conf" / "building_height_rules.yaml"
        )
        global_plan = self._plan_chunked_scope(job, calibration)
        source = self._cached_source_for_job(job)
        source_pbf = source.path
        source_snapshot_sha256 = sha256_file(source_pbf)
        storage_admission = self._admit_chunked_storage(
            global_plan,
            source_pbf=source_pbf,
        )
        input_identity = {
            "request": job.request,
            "geometry": job.geometry.to_dict(),
            "sourceRegion": {
                "id": job.source_region.id,
                "checksum": job.source_region.checksum,
            },
            "globalPlanSha256": global_plan.sha256,
        }
        chunk_policy_version = BuildingChunkPolicy().policy_version
        try:
            self.building_task_store.create_plan(
                parent_job_id=job.job_id,
                global_plan_sha256=global_plan.sha256,
                input_identity=input_identity,
                expected_output_block_count=len(global_plan.output_blocks),
                policy_version=chunk_policy_version,
                resource_model_version="building-resource-model-untrained-v1",
                stage="source_preparation",
                scheduling_weight=1,
                admission_priority=0,
                active_task_quota=1,
            )
            self.building_task_store.activate_observed_plan(
                job.job_id,
                stage="source_preparation",
            )
            plan_record = self.building_task_store.reopen_failed_plan(
                job.job_id,
                stage="source_preparation",
            )
            coordinator_already_ready = bool(
                plan_record is not None and plan_record["state"] == "ready"
            )
            if not coordinator_already_ready:
                self.building_task_store.advance_plan_stage(
                    job.job_id, stage="source_preparation"
                )
            parent_root = (
                self.paths.work_root
                / job.job_id
                / "chunked-parent"
                / global_plan.sha256
            )
            parent_root.mkdir(parents=True, exist_ok=True)
            global_plan_path = parent_root / "global-plan.json"
            global_plan.write(global_plan_path)
        except (BuildingChunkSchedulingYield, BuildingCacheRetryRequired):
            raise
        except Exception:
            self._mark_chunked_plan_failed(job.job_id)
            raise

        calibration_execution: dict[str, Any] = {}
        try:
            with self._parent_phase_reservation(
                parent_job_id=job.job_id,
                phase="source_preparation",
                worker_id=worker_id,
                worker_capability=worker_capability,
                cancellation_check=cancellation_check,
            ) as phase_cancellation_check:
                calibration_manifest, calibration_generation = (
                    self._ensure_selected_calibration_generation(
                        source_pbf,
                        source_snapshot_sha256,
                        global_plan,
                        temporary_parent=parent_root,
                        on_phase_progress=on_phase_progress,
                        execution_sink=calibration_execution,
                        cancellation_check=phase_cancellation_check,
                    )
                )
                source_index_manifest, source_index = (
                    self._prepare_chunked_source_index(
                        source_pbf,
                        source_snapshot_sha256,
                        global_plan,
                        parent_root,
                        on_phase_progress=on_phase_progress,
                        cancellation_check=phase_cancellation_check,
                    )
                )
        except (BuildingChunkSchedulingYield, BuildingCacheRetryRequired):
            raise
        except Exception:
            self._mark_chunked_plan_failed(job.job_id)
            raise
        try:
            self._freeze_chunked_inputs(
                job,
                source_snapshot_sha256=source_snapshot_sha256,
                global_plan=global_plan,
                calibration_generation=calibration_generation,
            )
            building_identity = selected_building_identity(
                source_snapshot_sha256=source_snapshot_sha256,
                rules_path=(
                    self.paths.osm_extract_root
                    / "conf"
                    / "building_height_rules.yaml"
                ),
                scope_plan=global_plan,
                calibration_generation=calibration_generation,
            )
            block_cache_identity = selected_building_block_cache_identity(
                source_snapshot_sha256=source_snapshot_sha256,
                rules_path=(
                    self.paths.osm_extract_root
                    / "conf"
                    / "building_height_rules.yaml"
                ),
                scope_plan=global_plan,
                calibration_generation=dict(calibration_generation),
                allow_dense_buildings=self._allow_dense_buildings(job),
                building_pages=self._building_pages_enabled(job),
            )
            partition_path = parent_root / "partition-plan.json"
            if partition_path.is_file():
                try:
                    partition = BuildingPartitionPlan.read(
                        partition_path,
                        global_plan_sha256=global_plan.sha256,
                        expected_blocks=global_plan.output_blocks,
                    )
                except BuildingChunkPlanningError as exc:
                    raise BuildingScopeError(exc.code, str(exc)) from exc
            else:
                cache_workloads: dict[MapBlock, BlockWorkload] = {}
                for block in global_plan.output_blocks:
                    try:
                        read_building_block_receipts(
                            self.paths.building_cache_root,
                            block_cache_identity,
                            (block,),
                        )
                    except BuildingBlockReceiptError:
                        cache_workloads[block] = BlockWorkload(block=block)
                    else:
                        cache_workloads[block] = BlockWorkload(
                            block=block,
                            cache_hit=True,
                        )
                partition = partition_global_building_plan(
                    global_plan,
                    workloads=cache_workloads,
                )
                partition.write(partition_path)
            self.building_task_store.create_plan(
                parent_job_id=job.job_id,
                global_plan_sha256=global_plan.sha256,
                input_identity=input_identity,
                expected_output_block_count=len(global_plan.output_blocks),
                policy_version=partition.policy.policy_version,
                resource_model_version="building-resource-model-untrained-v1",
                stage="chunk_planning",
                scheduling_weight=1,
                admission_priority=0,
                active_task_quota=1,
            )
            if not coordinator_already_ready:
                self.building_task_store.advance_plan_stage(
                    job.job_id, stage="chunk_planning"
                )
            self._persist_chunked_partition(
                job,
                partition=partition,
                cache_identity_sha256=block_cache_identity[
                    "cacheIdentitySha256"
                ],
            )
            if not coordinator_already_ready:
                self.building_task_store.advance_plan_stage(
                    job.job_id, stage="building_chunks"
                )
        except (BuildingChunkSchedulingYield, BuildingCacheRetryRequired):
            raise
        except Exception:
            self._mark_chunked_plan_failed(job.job_id)
            raise

        resource_metrics: dict[str, Any] = {
            "mode": self.building_scope_mode,
            "globalPlanSha256": global_plan.sha256,
            "partitionPlanSha256": partition.sha256,
            "buildingIdentitySha256": building_identity["identitySha256"],
            "sourceSnapshotSha256": source_snapshot_sha256,
            "sourceIndex": source_index,
            "calibrationGeneration": calibration_execution,
            "calibrationManifestSha256": calibration_generation["manifestSha256"],
            "chunkCount": len(partition.chunks),
            "cacheHitBlockCount": len(partition.cache_hit_blocks),
            "cacheIdentitySha256": block_cache_identity["cacheIdentitySha256"],
            "storageAdmission": storage_admission,
        }
        try:
            completed_task_count = 0

            def yield_after_quantum() -> None:
                nonlocal completed_task_count
                completed_task_count += 1
                if (
                    max_tasks_per_run is not None
                    and completed_task_count >= max_tasks_per_run
                    and any(
                        candidate.state == "pending"
                        for candidate in self.building_task_store.list_tasks(
                            job.job_id
                        )
                    )
                ):
                    raise BuildingChunkSchedulingYield()

            while True:
                if cancellation_check is not None and cancellation_check():
                    self.building_task_store.cancel_plan(job.job_id)
                    raise BuildingScopeError(
                        "building_chunks_incomplete",
                        "chunked building execution was cancelled",
                    )
                claimed = self.building_task_store.claim_next(
                    worker_id=worker_id,
                    parent_job_id=job.job_id,
                    lease_seconds=CHUNK_TASK_LEASE_SECONDS,
                    worker_capability=worker_capability,
                )
                if claimed is None:
                    pending = tuple(
                        task
                        for task in self.building_task_store.list_tasks(job.job_id)
                        if task.state == "pending"
                    )
                    if pending:
                        availability = (
                            self.building_task_store.pending_task_availability(
                                job.job_id
                            )
                        )
                        if (
                            availability["eligible"] == 0
                            and availability["deferred"] > 0
                        ):
                            raise BuildingChunkSchedulingYield()
                        if (
                            max_tasks_per_run is not None
                            and self.building_task_store.resource_capacity_occupied(
                                worker_capability=worker_capability
                            )
                        ):
                            raise BuildingChunkSchedulingYield()
                        raise BuildingScopeError(
                            "building_resource_admission",
                            "no worker has enough admitted capacity for the next building chunk",
                        )
                    failed = tuple(
                        task
                        for task in self.building_task_store.list_tasks(job.job_id)
                        if task.state == "failed"
                    )
                    if failed:
                        terminal = self._terminal_chunk_failure(failed[0])
                        terminal.diagnostic = self._durable_limit_diagnostic(
                            job.job_id, failed[0]
                        )
                        raise terminal
                    break
                task = claimed.task
                child_scope = plan_building_chunk_scope(
                    global_plan,
                    tuple(MapBlock(x, y) for x, y in task.blocks),
                )
                lease_heartbeat = _TaskLeaseHeartbeat(
                    self.building_task_store,
                    task_id=task.task_id,
                    worker_id=worker_id,
                    lease_token=claimed.lease_token,
                    lease_seconds=CHUNK_TASK_LEASE_SECONDS,
                )
                lease_heartbeat.start()
                self._active_task_command_metrics_cursor = (
                    self._command_execution_metrics_cursor()
                )
                task_started_monotonic = time.monotonic()

                def task_cancellation_check() -> bool:
                    return (
                        lease_heartbeat.lost
                        or self._chunk_task_cancellation_requested(
                            cancellation_check=cancellation_check,
                            started_monotonic=task_started_monotonic,
                            hard_seconds=partition.policy.wall_time_hard_seconds,
                        )
                    )

                scan_failure: BuildingScopeError | None = None
                cache_hit_task = False
                try:
                    if task.kind == "building_workload_scan":
                        receipt, scan_metrics = self._run_building_workload_scan(
                            source_index_manifest,
                            source_snapshot_sha256,
                            child_scope,
                            parent_root / "workload-scans" / task.task_id,
                            on_phase_progress=on_phase_progress,
                            cancellation_check=task_cancellation_check,
                        )
                        completed_scan = self.building_task_store.complete_workload_scan(
                            task.task_id,
                            worker_id=worker_id,
                            lease_token=claimed.lease_token,
                            workload_receipt=receipt,
                            actual_resource=scan_metrics,
                            phase_timings=scan_metrics.get("phaseTimings"),
                            peak_rss_bytes=scan_metrics.get("peakResidentBytes"),
                            worker_capability=worker_capability,
                        )
                        if completed_scan.state == "failed":
                            scan_failure = BuildingScopeError(
                                "building_pathological_block",
                                "one building block exceeds worker memory policy",
                            )
                    elif task.kind == "building_chunk":
                        predicted = task.predicted_resource or {}
                        cache_hit_task = predicted.get("cacheHit") is True
                        if cache_hit_task:
                            self._publish_cached_chunk_receipts(
                                task_id=task.task_id,
                                worker_id=worker_id,
                                lease_token=claimed.lease_token,
                                cache_identity=block_cache_identity,
                                blocks=child_scope.output_blocks,
                            )
                        else:
                            workload_receipt = self._workload_receipt_for_task(
                                task.task_id
                            )
                            self.build_building_chunk(
                                job,
                                scope_plan=child_scope,
                                source_pbf=source_pbf,
                                source_snapshot_sha256=source_snapshot_sha256,
                                source_index_manifest=source_index_manifest,
                                calibration_manifest=calibration_manifest,
                                calibration_generation=calibration_generation,
                                workload_receipt=workload_receipt,
                                task_id=task.task_id,
                                worker_id=worker_id,
                                lease_token=claimed.lease_token,
                                on_progress=on_progress,
                                on_phase_progress=on_phase_progress,
                                cancellation_check=task_cancellation_check,
                            )
                    else:
                        raise BuildingTaskStoreError("unknown building task kind")
                except BuildingBlockReceiptError as exc:
                    lease_heartbeat.stop()
                    if cache_hit_task:
                        self.building_task_store.invalidate_cache_for_retry(
                            job.job_id,
                            blocks=task.blocks,
                            cache_identity_sha256=block_cache_identity[
                                "cacheIdentitySha256"
                            ],
                            typed_failure=exc.code,
                            task_id=task.task_id,
                            worker_id=worker_id,
                            lease_token=claimed.lease_token,
                        )
                        yield_after_quantum()
                        continue
                    self.building_task_store.fail(
                        task.task_id,
                        worker_id=worker_id,
                        lease_token=claimed.lease_token,
                        typed_failure=exc.code,
                        transient=False,
                        actual_resource=self._last_task_failure_resource(),
                        peak_rss_bytes=self._last_task_failure_peak_rss(),
                    )
                    raise
                except BuildingChunkSplitRequired as exc:
                    lease_heartbeat.stop()
                    self.building_task_store.split_runtime_task(
                        task.task_id,
                        worker_id=worker_id,
                        lease_token=claimed.lease_token,
                        reason=exc.code,
                    )
                    yield_after_quantum()
                    continue
                except BuildingScopeError as exc:
                    lease_heartbeat.stop()
                    if lease_heartbeat.lost:
                        raise BuildingChunkSchedulingYield() from exc
                    if (
                        exc.code in _CHUNK_SPLIT_FAILURE_CODES
                        and len(task.blocks) > 1
                    ):
                        self.building_task_store.split_runtime_task(
                            task.task_id,
                            worker_id=worker_id,
                            lease_token=claimed.lease_token,
                            reason=exc.code,
                        )
                        yield_after_quantum()
                        continue
                    typed_failure = (
                        "building_pathological_block"
                        if len(task.blocks) == 1
                        and exc.code in _PATHOLOGICAL_BLOCK_FAILURE_CODES
                        else exc.code
                    )
                    failure_resource = self._last_task_failure_resource()
                    limit_diagnostic = sanitize_limit_diagnostic(
                        getattr(exc, "diagnostic", None)
                    )
                    if limit_diagnostic is not None:
                        failure_resource = {
                            **(failure_resource or {}),
                            "limitDiagnostic": limit_diagnostic,
                        }
                    if typed_failure != exc.code:
                        failure_resource = {
                            **(failure_resource or {}),
                            "rootFailureCode": exc.code,
                        }
                    failed_task = self.building_task_store.fail(
                        task.task_id,
                        worker_id=worker_id,
                        lease_token=claimed.lease_token,
                        typed_failure=typed_failure,
                        transient=self._chunk_failure_is_transient(
                            exc,
                            typed_failure,
                        ),
                        actual_resource=failure_resource,
                        peak_rss_bytes=self._last_task_failure_peak_rss(),
                    )
                    if failed_task.state == "pending":
                        yield_after_quantum()
                        continue
                    if self._chunk_failure_is_transient(exc, typed_failure):
                        raise self._terminal_chunk_failure(failed_task) from exc
                    raise
                except Exception as exc:
                    lease_heartbeat.stop()
                    if lease_heartbeat.lost:
                        raise BuildingChunkSchedulingYield() from exc
                    typed_failure = getattr(exc, "code", None) or (
                        "building_chunk_execution_failed"
                    )
                    transient = self._chunk_failure_is_transient(
                        exc,
                        str(typed_failure),
                    )
                    failed_task = self.building_task_store.fail(
                        task.task_id,
                        worker_id=worker_id,
                        lease_token=claimed.lease_token,
                        typed_failure=str(typed_failure),
                        transient=transient,
                        actual_resource=self._last_task_failure_resource(),
                        peak_rss_bytes=self._last_task_failure_peak_rss(),
                    )
                    if failed_task.state == "pending":
                        yield_after_quantum()
                        continue
                    if transient:
                        raise self._terminal_chunk_failure(failed_task) from exc
                    raise
                else:
                    lease_heartbeat.stop()
                if scan_failure is not None:
                    raise scan_failure
                progress = self.building_task_store.progress(job.job_id)
                if progress is not None:
                    self._emit_phase_progress(
                        on_phase_progress,
                        phase="building_chunks",
                        unit="blocks",
                        completed=progress["completedBlocks"],
                        total=progress["totalBlocks"],
                        total_blocks=progress["totalBlocks"],
                        indeterminate=False,
                    )
                yield_after_quantum()

            if on_status is not None:
                on_status(JobStatus.EXTRACTING_PBF)
            with self._parent_phase_reservation(
                parent_job_id=job.job_id,
                phase="map_assembly",
                worker_id=worker_id,
                worker_capability=worker_capability,
                cancellation_check=cancellation_check,
            ) as phase_cancellation_check:
                result = self.assemble_building_chunks(
                    job,
                    global_plan=global_plan,
                    source_pbf=source_pbf,
                    source_snapshot_sha256=source_snapshot_sha256,
                    source_index=source_index,
                    source_index_manifest=source_index_manifest,
                    calibration_manifest=calibration_manifest,
                    calibration_generation=calibration_generation,
                    parent_job_id=job.job_id,
                    on_progress=on_progress,
                    on_phase_progress=on_phase_progress,
                    artifact_publication_lease=artifact_publication_lease,
                    on_artifact_pending=on_artifact_pending,
                    cancellation_check=phase_cancellation_check,
                    coordinator_already_ready=coordinator_already_ready,
                )
            resource_metrics["receiptSetSha256"] = self.building_task_store.receipt_set_sha256(
                job.job_id
            )
            resource_metrics["progress"] = self.building_task_store.progress(job.job_id)
            if result.artifact_metrics is None:
                result.artifact_metrics = {}
            existing_preprocessing = result.artifact_metrics.get(
                "buildingPreprocessing"
            )
            if isinstance(existing_preprocessing, dict):
                # Preserve the identity-bearing summary emitted into the
                # archive manifest; runtime capability/RSS evidence is
                # additive and must not replace it for API callers.
                existing_preprocessing["resource"] = resource_metrics
            else:
                result.artifact_metrics["buildingPreprocessing"] = resource_metrics
            return result
        except BuildingChunkSchedulingYield:
            raise
        except BuildingCacheRetryRequired:
            if max_tasks_per_run is not None:
                raise BuildingChunkSchedulingYield()
            return self.build_chunked(
                job,
                worker_id=worker_id,
                worker_capability=worker_capability,
                on_status=on_status,
                on_progress=on_progress,
                on_phase_progress=on_phase_progress,
                on_artifact_pending=on_artifact_pending,
                artifact_publication_lease=artifact_publication_lease,
                cancellation_check=cancellation_check,
                max_tasks_per_run=max_tasks_per_run,
            )
        except Exception:
            self._mark_chunked_plan_failed(job.job_id)
            raise

    def _mark_chunked_plan_failed(self, parent_job_id: str) -> None:
        if self.building_task_store is None:
            return
        try:
            plan = self.building_task_store.get_plan(parent_job_id)
            if plan is not None and plan["state"] not in {
                "observed",
                "cancelled",
                "failed",
                "ready",
            }:
                self.building_task_store.set_plan_stage(
                    parent_job_id, stage="failed", state="failed"
                )
        except Exception:
            # Preserve the original preparation/execution failure. The public
            # job still fails and maintenance can surface a coordinator fault.
            pass

    def _last_task_failure_resource(self) -> dict[str, Any] | None:
        """Return bounded child-command observations for a failed task.

        A chunk can fail before it reaches ``mark_ready`` (for example while
        a conversion subprocess emits a typed relation failure). Preserve the
        command wall time, process-tree peak RSS, and cgroup event deltas in the
        durable attempt row so a failed task remains useful for resource-model
        training and diagnosis.
        """

        metrics = self._active_task_command_execution_metrics()
        if not metrics:
            return None
        return {
            "commandMetrics": list(metrics),
            "lastCommand": deepcopy(metrics[-1]),
        }

    @staticmethod
    def _chunk_task_cancellation_requested(
        *,
        cancellation_check,
        started_monotonic: float,
        hard_seconds: int,
        now_monotonic: float | None = None,
    ) -> bool:
        if cancellation_check is not None and cancellation_check():
            return True
        current = time.monotonic() if now_monotonic is None else now_monotonic
        if current - started_monotonic > hard_seconds:
            raise BuildingScopeError(
                "building_chunk_wall_time_exceeded",
                "building chunk exceeded the hard wall-time policy",
            )
        return False

    @staticmethod
    def _chunk_failure_is_transient(exc: BaseException, typed_failure: str) -> bool:
        if isinstance(exc, BuildingScopeError):
            if typed_failure in _TRANSIENT_CHUNK_FAILURE_CODES:
                return True
            # A subprocess can report a deterministic typed guard, relation,
            # oversize, or OOM failure. Its CalledProcessError cause does not
            # make that explicit producer result transient.
            if typed_failure != "building_chunk_execution_failed":
                return False
        current: BaseException | None = exc
        visited: set[int] = set()
        while current is not None and id(current) not in visited:
            visited.add(id(current))
            if isinstance(current, (OSError, subprocess.CalledProcessError)):
                return True
            current = current.__cause__ or current.__context__
        return False

    @staticmethod
    def _terminal_chunk_failure(task) -> BuildingScopeError:
        root_failure_code = task.typed_error or "building_chunk_execution_failed"
        if task.transient_attempts >= MAX_TRANSIENT_TASK_ATTEMPTS:
            return BuildingChunkRetryExhausted(
                task_id=task.task_id,
                root_failure_code=root_failure_code,
            )
        if root_failure_code not in _BUILDING_FAILURE_CODES:
            root_failure_code = "building_chunk_execution_failed"
        return BuildingScopeError(
            root_failure_code,
            "building chunk has a terminal durable failure",
        )

    def _durable_limit_diagnostic(self, job_id: str, task) -> dict[str, Any] | None:
        """Read the limit diagnostic a failed task recorded in its attempt row.

        A deterministic block-limit failure seen by another worker keeps its
        subtype, block, measured value and limit in the job error this way.
        """
        if task.typed_error not in _SINGLE_BLOCK_LIMIT_FAILURE_CODES:
            return None
        try:
            attempts = self.building_task_store.list_attempts(job_id)
        except Exception:
            return None
        for attempt in reversed(attempts):
            if attempt.get("task_id") != task.task_id:
                continue
            try:
                resource = json.loads(attempt.get("actual_resource_json") or "null")
            except (TypeError, ValueError):
                continue
            if isinstance(resource, dict):
                diagnostic = sanitize_limit_diagnostic(resource.get("limitDiagnostic"))
                if diagnostic is not None:
                    return diagnostic
        return None

    def _last_task_failure_peak_rss(self) -> int | None:
        return self._maximum_command_peak_rss(
            self._active_task_command_execution_metrics()
        )

    def _plan_chunked_scope(self, job: MapJob, calibration=None) -> GlobalBuildingPlan:
        calibration = calibration or load_building_calibration_window(
            self.paths.osm_extract_root / "conf" / "building_height_rules.yaml"
        )
        plan = plan_global_building_scope(
            job,
            calibration_cell_size_meters=calibration.cell_size_meters,
            calibration_halo_cells=calibration.halo_cells,
            calibration_minimum_samples=calibration.minimum_samples,
        )
        frozen = job.building_preprocessing_inputs
        if frozen is not None:
            expected = frozen.get("globalPlan")
            actual = {**plan.document, "globalPlanSha256": plan.sha256}
            if expected is not None and expected != actual:
                raise BuildingScopeError(
                    "building_scope_policy_invalid",
                    "frozen global building plan changed before retry",
                )
        return plan

    def _admit_chunked_storage(
        self,
        global_plan: GlobalBuildingPlan,
        *,
        source_pbf: Path,
    ) -> dict[str, Any]:
        try:
            source_bytes = source_pbf.stat().st_size
            self.paths.building_cache_root.mkdir(parents=True, exist_ok=True)
            free_bytes = shutil.disk_usage(self.paths.building_cache_root).free
            return building_storage_admission(
                estimated_archive_bytes=int(
                    global_plan.summary()["estimatedArchiveBytes"]
                ),
                source_bytes=source_bytes,
                free_bytes=free_bytes,
                cache_max_bytes=self._configured_building_storage_bytes(
                    "MAP_PLATFORM_BUILDING_BLOCK_CACHE_MAX_BYTES",
                    DEFAULT_BUILDING_BLOCK_CACHE_MAX_BYTES,
                ),
                attempt_max_bytes=self._configured_building_storage_bytes(
                    "MAP_PLATFORM_BUILDING_ATTEMPT_STORAGE_MAX_BYTES",
                    DEFAULT_BUILDING_ATTEMPT_STORAGE_MAX_BYTES,
                ),
                reserve_bytes=self._configured_building_storage_bytes(
                    "MAP_PLATFORM_BUILDING_STORAGE_RESERVE_BYTES",
                    DEFAULT_BUILDING_STORAGE_RESERVE_BYTES,
                ),
            )
        except BuildingScopeError:
            raise
        except (BuildingStorageAdmissionError, OSError, TypeError, ValueError) as exc:
            raise BuildingScopeError(
                "building_storage_admission",
                str(exc),
            ) from exc

    @staticmethod
    def _configured_building_storage_bytes(name: str, default: int) -> int:
        raw = os.environ.get(name)
        if raw is None or not raw.strip():
            return default
        try:
            value = int(raw)
        except ValueError as exc:
            raise BuildingScopeError(
                "building_storage_admission",
                f"{name} must be a positive byte count",
            ) from exc
        if value <= 0:
            raise BuildingScopeError(
                "building_storage_admission",
                f"{name} must be a positive byte count",
            )
        return value

    def _freeze_chunked_inputs(
        self,
        job: MapJob,
        *,
        source_snapshot_sha256: str,
        global_plan: GlobalBuildingPlan,
        calibration_generation: Mapping[str, Any],
    ) -> None:
        frozen = {
            "sourceSnapshotSha256": source_snapshot_sha256,
            "globalPlan": {**global_plan.document, "globalPlanSha256": global_plan.sha256},
            "calibrationGeneration": deepcopy(dict(calibration_generation)),
        }
        previous = job.building_preprocessing_inputs
        if previous is not None:
            for key in ("sourceSnapshotSha256", "globalPlan", "calibrationGeneration"):
                if previous.get(key) != frozen[key]:
                    raise BuildingScopeError(
                        "building_scope_policy_invalid",
                        "frozen chunked building inputs changed before retry",
                    )
            return
        job.building_preprocessing_inputs = frozen

    def _prepare_chunked_source_index(
        self,
        source_pbf: Path,
        source_snapshot_sha256: str,
        global_plan: GlobalBuildingPlan,
        parent_root: Path,
        *,
        on_phase_progress=None,
        cancellation_check=None,
    ) -> tuple[Path, dict[str, Any]]:
        scripts_root = self.paths.osm_extract_root / "scripts"
        result_path = parent_root / "source-index-result.json"
        self._restore_prepared_source_index(source_snapshot_sha256)
        self._run_preprocessing_command(
            [
                sys.executable,
                str(scripts_root / "build_building_source_index.py"),
                "--source-pbf",
                str(source_pbf),
                "--source-sha256",
                source_snapshot_sha256,
                "--cache-root",
                str(self.paths.building_cache_root),
                "--result-json",
                str(result_path),
                *self._source_preparation_flags(source_snapshot_sha256),
            ],
            cwd=scripts_root,
            policy=SOURCE_INDEX_COMMAND_POLICY,
            on_phase_progress=on_phase_progress,
            default_unit="source_index",
            total_blocks=len(global_plan.output_blocks),
            cancellation_check=cancellation_check,
        )
        try:
            source_index = json.loads(result_path.read_bytes())
            manifest = Path(source_index.pop("manifestPath"))
        except (OSError, TypeError, ValueError, KeyError) as exc:
            raise BuildingScopeError(
                "building_relation_incomplete",
                "chunked source index did not publish valid metadata",
            ) from exc
        if (
            source_index.get("sourceSnapshotSha256") != source_snapshot_sha256
            or not manifest.is_file()
        ):
            raise BuildingScopeError(
                "building_relation_incomplete",
                "chunked source index identity is invalid",
            )
        return manifest, source_index

    def _prepared_source_required(self, source_snapshot_sha256: str) -> bool:
        return (self.source_preparation_mode == "prepared-only"
                or source_snapshot_sha256 in self.prepared_source_snapshots)

    def _source_preparation_flags(self, source_snapshot_sha256: str) -> list[str]:
        return ["--require-ready"] if self._prepared_source_required(source_snapshot_sha256) else []

    def _prepared_source_restore_limit(self) -> int:
        return self._configured_building_storage_bytes(
            "MAP_PLATFORM_SOURCE_PREPARATION_MAX_RESTORE_BYTES", 64 * 1024 * 1024 * 1024,
        )

    def _restore_prepared_source_index(self, source_snapshot_sha256: str) -> None:
        if self._prepared_source_required(source_snapshot_sha256) and self.prepared_source_catalog is not None:
            _, root = source_index_location(self.paths.building_cache_root, source_snapshot_sha256)
            if (root / "manifest.json").is_file():
                return
            self.prepared_source_catalog.restore_index(
                self.paths.building_cache_root, source_snapshot_sha256,
                max_bytes=self._prepared_source_restore_limit(),
            )

    def _persist_chunked_partition(
        self,
        job: MapJob,
        *,
        partition,
        cache_identity_sha256: str,
    ) -> None:
        # The task store's idempotent insertion is the resume boundary.  Shadow
        # records created by an earlier attempt are compatible when their
        # canonical parent identity matches this request.
        task_specs: list[BuildingTaskSpec] = []
        for chunk in partition.chunks:
            kind = (
                "building_workload_scan"
                if chunk.workload.requires_exact_workload_scan
                else "building_chunk"
            )
            blocks = tuple((block.x, block.y) for block in chunk.blocks)
            task_specs.append(
                BuildingTaskSpec(
                    task_id=deterministic_building_task_id(
                        parent_job_id=job.job_id,
                        kind=kind,
                        blocks=blocks,
                        chunk_plan_sha256=partition.sha256,
                        split_depth=chunk.split_depth,
                    ),
                    parent_job_id=job.job_id,
                    kind=kind,
                    blocks=blocks,
                    chunk_plan_sha256=partition.sha256,
                    split_depth=chunk.split_depth,
                    predicted_resource={
                        "sourceAreaM2": chunk.workload.source_area_m2,
                        "closureObjects": chunk.workload.closure_objects,
                        "estimatedPeakMemoryBytes": (
                            chunk.workload.estimated_peak_memory_bytes
                            if chunk.workload.estimated_peak_memory_bytes is not None
                            else DEFAULT_UNKNOWN_WORKLOAD_MEMORY_RESERVATION_BYTES
                        ),
                        "memoryEstimateSource": (
                            "partition"
                            if chunk.workload.estimated_peak_memory_bytes is not None
                            else CONSERVATIVE_MEMORY_MODEL_VERSION
                        ),
                        "estimatedWallSeconds": chunk.workload.estimated_wall_seconds,
                        "requiresExactWorkloadScan": chunk.workload.requires_exact_workload_scan,
                    },
                )
            )
        for block in partition.cache_hit_blocks:
            blocks = ((block.x, block.y),)
            task_specs.append(
                BuildingTaskSpec(
                    task_id=deterministic_building_task_id(
                        parent_job_id=job.job_id,
                        kind="building_chunk",
                        blocks=blocks,
                        chunk_plan_sha256=partition.sha256,
                        split_depth=0,
                    ),
                    parent_job_id=job.job_id,
                    kind="building_chunk",
                    blocks=blocks,
                    chunk_plan_sha256=partition.sha256,
                    predicted_resource={
                        "cacheHit": True,
                        "cacheIdentitySha256": cache_identity_sha256,
                        "estimatedPeakMemoryBytes": 0,
                        "memoryEstimateSource": "cache_receipt",
                        "estimatedWallSeconds": 0,
                    },
                )
            )
        resumable_specs: list[BuildingTaskSpec] = []
        for spec in task_specs:
            existing = self.building_task_store.get_task(spec.task_id)
            # A completed exact workload scan deliberately keeps the stable
            # scan task ID while changing its durable kind to building_chunk.
            # Do not reinsert the pre-scan identity on resume.
            if (
                existing is not None
                and spec.kind == "building_workload_scan"
                and existing.kind == "building_chunk"
            ):
                continue
            resumable_specs.append(spec)
        if resumable_specs:
            self.building_task_store.add_tasks(resumable_specs)

    def _run_building_workload_scan(
        self,
        source_index_manifest: Path,
        source_snapshot_sha256: str,
        scope_plan: ScopePlan,
        work_root: Path,
        *,
        on_phase_progress=None,
        cancellation_check=None,
    ) -> tuple[dict[str, Any], dict[str, Any]]:
        """Produce the exact indexed closure receipt for one child scope."""

        scripts_root = self.paths.osm_extract_root / "scripts"
        work_root.mkdir(parents=True, exist_ok=True)
        scope_path = work_root / "scope-plan.json"
        closure_path = work_root / "building-closure-plan.json"
        ids_path = work_root / "building-closure-ids.txt"
        scope_plan.write(scope_path)
        started = time.perf_counter()
        self._run_preprocessing_command(
            [
                sys.executable,
                str(scripts_root / "build_building_closure.py"),
                "--source-index-manifest",
                str(source_index_manifest),
                "--scope-plan",
                str(scope_path),
                "--closure-plan",
                str(closure_path),
                "--ids-output",
                str(ids_path),
            ],
            cwd=scripts_root,
            policy=BUILDING_PREPROCESSING_COMMAND_POLICY,
            on_phase_progress=on_phase_progress,
            default_unit="relation_closure",
            total_blocks=len(scope_plan.output_blocks),
            cancellation_check=cancellation_check,
        )
        try:
            closure = json.loads(closure_path.read_bytes())
            if not isinstance(closure, dict):
                raise ValueError("closure plan is not an object")
            closure_sha256 = closure.get("closurePlanSha256")
            if not isinstance(closure_sha256, str) or not re.fullmatch(
                r"[0-9a-f]{64}", closure_sha256
            ):
                raise ValueError("closure plan identity is invalid")
            sys.path.insert(0, str(scripts_root))
            from build_building_closure import output_bounds_e7
            from building_source_index import BuildingSourceIndex

            # The source-index cache was sealed and identity-checked by the
            # parent preparation step.  Workload scans must reuse that
            # immutable manifest without re-auditing the multi-GB SQLite
            # database for every child scope.
            index = BuildingSourceIndex.from_manifest(
                source_index_manifest,
                validate_database=False,
            )
            workload = index.workload_for_bounds(
                output_bounds_e7(scope_plan.document),
                maximum_objects=scope_plan.document["policy"][
                    "maxRelationObjectsPerJob"
                ],
                calibration_cell_size_meters=scope_plan.document["calibration"][
                    "cellSizeMeters"
                ],
                calibration_halo_cells=scope_plan.document["calibration"][
                    "haloCells"
                ],
            )
            if not isinstance(workload, dict):
                raise ValueError("source-index workload is not an object")
        except Exception as exc:
            raise BuildingScopeError(
                getattr(exc, "code", "building_relation_incomplete"),
                "chunked workload receipt is unavailable",
            ) from exc
        finally:
            try:
                sys.path.remove(str(scripts_root))
            except ValueError:
                pass
        if closure.get("sourceSnapshotSha256") != source_snapshot_sha256:
            raise BuildingScopeError(
                "building_source_snapshot_changed",
                "chunked workload closure source identity changed",
            )
        for key in (
            "candidateKeys",
            "requiredRelationKeys",
            "requiredWayKeys",
            "requiredNodeKeys",
            "calibrationSampleCells",
        ):
            if list(workload.get(key, [])) != list(closure.get(key, [])):
                raise BuildingScopeError(
                    "building_workload_receipt_mismatch",
                    "chunked workload receipt does not match closure",
                )
        workload["closurePlanSha256"] = closure_sha256
        workload["calibrationTargetCells"] = closure.get("calibrationTargetCells", [])
        workload["calibrationSampleCells"] = closure.get("calibrationSampleCells", [])
        workload.setdefault("ringCount", None)
        workload.setdefault("holeCount", None)
        metrics = {
            "durationSeconds": round(time.perf_counter() - started, 6),
            "closure": {
                key: workload.get(key)
                for key in (
                    "relationCount",
                    "wayCount",
                    "nodeCount",
                    "totalObjectCount",
                    "storedRelationMemberCount",
                    "wayNodeReferenceCount",
                    "vertexCount",
                    "candidateOutlineCount",
                    "candidatePartCount",
                )
            },
            "peakResidentBytes": self._last_command_execution_metrics().get(
                "peakResidentBytes"
            ),
            "phaseTimings": {
                "relation_closure": round(time.perf_counter() - started, 6)
            },
        }
        return workload, metrics

    def _workload_receipt_for_task(self, task_id: str) -> dict[str, Any] | None:
        if self.building_task_store is None:
            return None
        return self.building_task_store.workload_receipt(task_id)

    def uses_selected_preprocessing(self, job: MapJob) -> bool:
        if not renderer_has_buildings(renderer_format_version(job.request)):
            return False
        frozen_mode = job.building_preprocessing_mode
        if frozen_mode is None:
            job.building_preprocessing_mode = self.building_scope_mode
        elif frozen_mode != self.building_scope_mode:
            raise BuildingScopeError(
                "building_scope_policy_invalid",
                "building preprocessing rollout mode changed before retry",
            )
        return self.building_scope_mode in {
            "selected",
            "chunked_allowlist",
            "chunked",
        }

    def uses_chunked_preprocessing(self, job: MapJob) -> bool:
        """Return whether this target-3 job must use the durable chunk path."""

        if not renderer_has_buildings(renderer_format_version(job.request)):
            return False
        return self.building_scope_mode in {"chunked_allowlist", "chunked"}

    @staticmethod
    def _attempt_id(job: MapJob) -> str:
        return re.sub(
            r"[^a-zA-Z0-9_-]",
            "-",
            job.worker_id or f"attempt-{job.attempts}",
        )

    def cleanup_failed_attempt(self, job: MapJob) -> bool:
        """Remove only this job attempt's temporary work directory."""
        attempt_root = self.paths.work_root / job.job_id / self._attempt_id(job)
        if not attempt_root.exists():
            return False
        shutil.rmtree(attempt_root)
        job_root = attempt_root.parent
        try:
            job_root.rmdir()
        except OSError:
            pass
        return True

    def _plan_selected_scope(self, job: MapJob, calibration=None) -> ScopePlan:
        calibration = calibration or load_building_calibration_window(
            self.paths.osm_extract_root / "conf" / "building_height_rules.yaml"
        )
        scope_plan = plan_building_scope(
            job,
            calibration_cell_size_meters=calibration.cell_size_meters,
            calibration_halo_cells=calibration.halo_cells,
            calibration_minimum_samples=calibration.minimum_samples,
        )
        frozen = job.building_preprocessing_inputs
        if frozen is not None:
            expected_scope = frozen.get("scopePlan")
            serialized_scope = {
                **scope_plan.document,
                "scopePlanSha256": scope_plan.sha256,
            }
            if expected_scope != serialized_scope:
                raise BuildingScopeError(
                    "building_scope_policy_invalid",
                    "frozen building scope changed before retry",
                )
        return scope_plan

    def _record_shadow_global_plan(
        self,
        job: MapJob,
        *,
        calibration,
        scope_diagnostics: dict[str, Any],
    ) -> None:
        try:
            global_plan = plan_global_building_scope(
                job,
                calibration_cell_size_meters=calibration.cell_size_meters,
                calibration_halo_cells=calibration.halo_cells,
                calibration_minimum_samples=calibration.minimum_samples,
            )
            partition = partition_global_building_plan(global_plan)
            try:
                self._persist_shadow_building_partition(
                    job,
                    global_plan=global_plan,
                    partition=partition,
                )
            except (BuildingTaskStoreError, OSError, TypeError, ValueError) as task_exc:
                scope_diagnostics["globalTaskStoreError"] = {
                    "code": getattr(
                        task_exc,
                        "code",
                        "building_task_store_unavailable",
                    )
                }
            scope_diagnostics["globalPlan"] = global_plan.summary()
            scope_diagnostics["globalPartition"] = {
                "partitionPlanSha256": partition.sha256,
                "chunkCount": len(partition.chunks),
                "cacheHitBlockCount": len(partition.cache_hit_blocks),
                "requiresExactWorkloadScan": sum(
                    1
                    for chunk in partition.chunks
                    if chunk.workload.requires_exact_workload_scan
                ),
                "chunks": [
                    {
                        "chunkId": chunk.chunk_id,
                        "blockCount": len(chunk.blocks),
                        "sourceAreaM2": chunk.workload.source_area_m2,
                        "targetViolations": list(chunk.workload.target_violations),
                        "hardViolations": list(chunk.workload.hard_violations),
                        "requiresExactWorkloadScan": (
                            chunk.workload.requires_exact_workload_scan
                        ),
                    }
                    for chunk in partition.chunks
                ],
            }
            print(
                "BUILDING_GLOBAL_PLAN:"
                + canonical_building_json(
                    {
                        "globalPlanSha256": global_plan.sha256,
                        **global_plan.summary(),
                        "partitionPlanSha256": partition.sha256,
                        "chunkCount": len(partition.chunks),
                        "requiresExactWorkloadScan": sum(
                            1
                            for chunk in partition.chunks
                            if chunk.workload.requires_exact_workload_scan
                        ),
                    }
                ).decode("utf-8"),
                flush=True,
            )
        except (
            BuildingScopeError,
            BuildingChunkPlanningError,
            TypeError,
            ValueError,
        ) as global_exc:
            scope_diagnostics["globalPlanError"] = {
                "code": getattr(
                    global_exc,
                    "code",
                    "building_global_plan_unavailable",
                )
            }

    def _persist_shadow_building_partition(
        self,
        job: MapJob,
        *,
        global_plan,
        partition,
    ) -> None:
        """Record a shadow plan without changing the authoritative build path."""

        if self.building_task_store is None:
            return
        input_identity = {
            "request": job.request,
            "geometry": job.geometry.to_dict(),
            "sourceRegion": {
                "id": job.source_region.id,
                "checksum": job.source_region.checksum,
            },
            "globalPlanSha256": global_plan.sha256,
        }
        task_specs: list[BuildingTaskSpec] = []
        for chunk in partition.chunks:
            kind = (
                "building_workload_scan"
                if chunk.workload.requires_exact_workload_scan
                else "building_chunk"
            )
            task_id = deterministic_building_task_id(
                parent_job_id=job.job_id,
                kind=kind,
                blocks=tuple((block.x, block.y) for block in chunk.blocks),
                chunk_plan_sha256=partition.sha256,
                split_depth=chunk.split_depth,
            )
            task_specs.append(
                BuildingTaskSpec(
                    task_id=task_id,
                    parent_job_id=job.job_id,
                    kind=kind,
                    blocks=tuple((block.x, block.y) for block in chunk.blocks),
                    chunk_plan_sha256=partition.sha256,
                    split_depth=chunk.split_depth,
                    predicted_resource={
                        "sourceAreaM2": chunk.workload.source_area_m2,
                        "closureObjects": chunk.workload.closure_objects,
                        "estimatedPeakMemoryBytes": (
                            chunk.workload.estimated_peak_memory_bytes
                            if chunk.workload.estimated_peak_memory_bytes is not None
                            else DEFAULT_UNKNOWN_WORKLOAD_MEMORY_RESERVATION_BYTES
                        ),
                        "memoryEstimateSource": (
                            "partition"
                            if chunk.workload.estimated_peak_memory_bytes is not None
                            else CONSERVATIVE_MEMORY_MODEL_VERSION
                        ),
                        "estimatedWallSeconds": chunk.workload.estimated_wall_seconds,
                        "quotaUnits": max(1, chunk.workload.missing_block_count),
                        "requiresExactWorkloadScan": (
                            chunk.workload.requires_exact_workload_scan
                        ),
                        "targetViolations": list(chunk.workload.target_violations),
                        "hardViolations": list(chunk.workload.hard_violations),
                    },
                )
            )
        self.building_task_store.publish_observed_plan(
            parent_job_id=job.job_id,
            global_plan_sha256=global_plan.sha256,
            input_identity=input_identity,
            expected_output_block_count=len(global_plan.output_blocks),
            policy_version=partition.policy.policy_version,
            resource_model_version="building-resource-model-untrained-v1",
            tasks=task_specs,
            scheduling_weight=1,
            admission_priority=0,
            active_task_quota=1,
        )

    def publish_building_chunk_receipts(
        self,
        *,
        task_id: str,
        worker_id: str,
        lease_token: str,
        cache_identity_path: Path,
        blocks: Iterable[MapBlock],
        validation_context: Mapping[str, Any] | None = None,
    ) -> dict[str, Any]:
        """Publish only cache entries reread and validated after extraction."""

        if self.building_task_store is None:
            raise BuildingTaskStoreError(
                "building task store is required for chunk receipt publication"
            )
        try:
            cache_identity = json.loads(cache_identity_path.read_bytes())
        except (OSError, TypeError, ValueError) as exc:
            raise BuildingBlockReceiptError(
                "building_block_cache_identity_invalid",
                "building block cache identity is unavailable",
            ) from exc
        receipts = read_building_block_receipts(
            self.paths.building_cache_root,
            cache_identity,
            blocks,
        )
        context = dict(validation_context or {})
        for receipt in receipts:
            validation = receipt.validation()
            validation.update(context)
            self.building_task_store.publish_receipt(
                task_id,
                worker_id=worker_id,
                lease_token=lease_token,
                block=(receipt.block.x, receipt.block.y),
                cache_identity_sha256=receipt.cache_identity_sha256,
                content_sha256=receipt.content_sha256,
                producer_identity=receipt.producer_identity(),
                validation=validation,
            )
        return {
            "receiptCount": len(receipts),
            "blocks": [[receipt.block.x, receipt.block.y] for receipt in receipts],
            "cacheIdentitySha256": receipts[0].cache_identity_sha256,
        }

    def _publish_cached_chunk_receipts(
        self,
        *,
        task_id: str,
        worker_id: str,
        lease_token: str,
        cache_identity: Mapping[str, Any],
        blocks: Iterable[MapBlock],
    ) -> None:
        """Promote already-valid cache entries without running the extractor."""

        if self.building_task_store is None:
            raise BuildingTaskStoreError(
                "building task store is required for cache receipt publication"
            )
        receipts = read_building_block_receipts(
            self.paths.building_cache_root,
            cache_identity,
            blocks,
        )
        for receipt in receipts:
            self.building_task_store.publish_receipt(
                task_id,
                worker_id=worker_id,
                lease_token=lease_token,
                block=(receipt.block.x, receipt.block.y),
                cache_identity_sha256=receipt.cache_identity_sha256,
                content_sha256=receipt.content_sha256,
                producer_identity=receipt.producer_identity(),
                validation={
                    **receipt.validation(),
                    "cacheHit": True,
                },
            )
        self.building_task_store.mark_ready(
            task_id,
            worker_id=worker_id,
            lease_token=lease_token,
            actual_resource={"cacheHit": True, "receiptCount": len(receipts)},
            peak_rss_bytes=0,
        )

    def assemble_building_chunks(
        self,
        job: MapJob,
        *,
        global_plan: GlobalBuildingPlan,
        source_pbf: Path,
        source_snapshot_sha256: str,
        source_index: Mapping[str, Any] | None = None,
        source_index_manifest: Path | None = None,
        calibration_manifest: Path,
        calibration_generation: Mapping[str, Any],
        parent_job_id: str | None = None,
        on_progress=None,
        on_phase_progress=None,
        artifact_publication_lease=None,
        on_artifact_pending=None,
        cancellation_check=None,
        coordinator_already_ready: bool = False,
    ) -> MapBuildResult:
        """Assemble one map using only validated canonical building blocks.

        This entry point deliberately has no fallback to building
        normalization.  The coordinator must have a receipt for every global
        output block before whole-map roads/labels are extracted and packaged.
        It is opt-in while the parent worker remains on the monolithic path.
        """

        if not renderer_has_buildings(renderer_format_version(job.request)):
            raise BuildingScopeError(
                "building_scope_policy_invalid",
                "building chunk assembly requires renderer format 3",
            )
        if not isinstance(global_plan, GlobalBuildingPlan):
            raise BuildingScopeError(
                "building_scope_policy_invalid", "global building plan is invalid"
            )
        if self.building_task_store is None:
            raise BuildingTaskStoreError(
                "building task store is required for chunk assembly"
            )
        parent_job_id = parent_job_id or job.job_id
        if not parent_job_id:
            raise BuildingTaskStoreError("parent job ID is required for chunk assembly")
        if sha256_file(source_pbf) != source_snapshot_sha256:
            raise BuildingScopeError(
                "building_source_snapshot_changed",
                "building source snapshot changed before chunk assembly",
            )
        scope_plan = plan_building_chunk_scope(
            global_plan, global_plan.output_blocks
        )
        expected_blocks = tuple(sorted(global_plan.output_blocks))
        plan_record = self.building_task_store.get_plan(parent_job_id)
        if plan_record is None or plan_record["state"] in {
            "cancelled",
            "failed",
        }:
            raise BuildingScopeError(
                "building_chunks_incomplete",
                "building parent plan is not assembleable",
            )
        unfinished_tasks = tuple(
            task
            for task in self.building_task_store.list_tasks(parent_job_id)
            if task.kind in {"building_chunk", "building_workload_scan"}
            and task.state not in {"ready", "split", "cancelled"}
        )
        if unfinished_tasks:
            raise BuildingScopeError(
                "building_chunks_incomplete",
                "building chunk tasks are not all ready for assembly",
            )
        receipt_rows = self.building_task_store.list_receipts(parent_job_id)
        receipt_by_block = {
            (int(row["block_x"]), int(row["block_y"])): row
            for row in receipt_rows
        }
        expected_keys = {(block.x, block.y) for block in expected_blocks}
        if set(receipt_by_block) != expected_keys:
            raise BuildingScopeError(
                "building_chunks_incomplete",
                "building chunk receipts do not cover the global output block set",
            )
        receipt_set_sha256 = self.building_task_store.receipt_set_sha256(
            parent_job_id
        )
        if receipt_set_sha256 is None:
            raise BuildingScopeError(
                "building_chunks_incomplete",
                "building chunk receipt set is incomplete",
            )
        try:
            expected_calibration = selected_calibration_identity(
                source_snapshot_sha256=source_snapshot_sha256,
                rules_path=(
                    self.paths.osm_extract_root / "conf" / "building_height_rules.yaml"
                ),
                scope_plan=scope_plan,
            )
            calibration_document = calibration_generation_from_manifest(
                calibration_manifest,
                source_snapshot_sha256=source_snapshot_sha256,
                calibration_key=expected_calibration["calibrationKey"],
                calibration_identity=expected_calibration,
            )
            if dict(calibration_document) != dict(calibration_generation):
                raise ValueError("calibration generation identity changed")
            cache_identity = selected_building_block_cache_identity(
                source_snapshot_sha256=source_snapshot_sha256,
                rules_path=(
                    self.paths.osm_extract_root / "conf" / "building_height_rules.yaml"
                ),
                scope_plan=scope_plan,
                calibration_generation=calibration_document,
                allow_dense_buildings=self._allow_dense_buildings(job),
                building_pages=self._building_pages_enabled(job),
            )
        except (OSError, TypeError, ValueError, KeyError) as exc:
            raise BuildingScopeError(
                "building_calibration_unavailable",
                "chunk assembly calibration generation is not compatible",
            ) from exc

        try:
            cache_receipts = read_building_block_receipts(
                self.paths.building_cache_root,
                cache_identity,
                expected_blocks,
            )
        except BuildingBlockReceiptError as exc:
            failed_blocks = (
                ((exc.block.x, exc.block.y),)
                if exc.block is not None
                else tuple((block.x, block.y) for block in expected_blocks)
            )
            self.building_task_store.invalidate_cache_for_retry(
                parent_job_id,
                blocks=failed_blocks,
                cache_identity_sha256=cache_identity["cacheIdentitySha256"],
                typed_failure=exc.code,
            )
            raise BuildingCacheRetryRequired() from exc
        for receipt in cache_receipts:
            row = receipt_by_block[(receipt.block.x, receipt.block.y)]
            if (
                row["cache_identity_sha256"] != receipt.cache_identity_sha256
                or row["content_sha256"] != receipt.content_sha256
            ):
                self.building_task_store.invalidate_cache_for_retry(
                    parent_job_id,
                    blocks=((receipt.block.x, receipt.block.y),),
                    cache_identity_sha256=cache_identity[
                        "cacheIdentitySha256"
                    ],
                    typed_failure="building_block_cache_invalid",
                )
                raise BuildingCacheRetryRequired()

        if not coordinator_already_ready:
            self.building_task_store.advance_plan_stage(
                parent_job_id, stage="map_assembly"
            )
        assembly_root = (
            self.paths.work_root
            / job.job_id
            / "building-assembly"
            / global_plan.sha256
        )
        if assembly_root.exists():
            shutil.rmtree(assembly_root)
        assembly_root.mkdir(parents=True, exist_ok=True)
        scope_plan_path = assembly_root / "scope-plan.json"
        scope_plan.write(scope_plan_path)
        cache_identity_path = assembly_root / "building-block-cache-identity.json"
        cache_identity_path.write_bytes(canonical_building_json(cache_identity) + b"\n")
        clipped_pbf = assembly_root / "clipped.osm.pbf"
        geojson_prefix = assembly_root / "features"
        raw_output_dir = assembly_root / "raw-map"
        pack_root = assembly_root / "pack"
        map_id = job.map_id or stable_map_id(job)
        job.map_id = map_id
        vectmap_output = pack_root / "VECTMAP" / map_id
        archive_path = assembly_root / f"{map_id}.zip"

        source_metrics = self._extract_pbf(
            job,
            source_pbf,
            clipped_pbf,
            bounds=scope_plan.source_bounds,
            force_bounds=True,
            scope_plan=scope_plan,
            source_snapshot_sha256=source_snapshot_sha256,
            cancellation_check=cancellation_check,
        )
        self._convert_to_geojson(
            job,
            clipped_pbf,
            geojson_prefix,
            bounds=scope_plan.source_bounds,
            cancellation_check=cancellation_check,
        )
        metrics = self._extract_features(
            job,
            geojson_prefix,
            raw_output_dir,
            bounds=scope_plan.source_bounds,
            on_progress=on_progress,
            scope_plan_path=scope_plan_path,
            source_index_manifest=source_index_manifest,
            calibration_manifest=calibration_manifest,
            calibration_source_sha256=source_snapshot_sha256,
            building_block_cache_identity_path=cache_identity_path,
            building_cache_only=True,
            on_phase_progress=on_phase_progress,
            planned_scope_marker=scope_plan.summary(),
            cancellation_check=cancellation_check,
        )
        self._stage_vectmap(raw_output_dir, vectmap_output)
        if not coordinator_already_ready:
            self.building_task_store.advance_plan_stage(
                parent_job_id, stage="artifact_validation"
            )
        metrics["buildingAssembly"] = {
            "schemaVersion": 1,
            "globalPlanSha256": global_plan.sha256,
            "scopePlanSha256": scope_plan.sha256,
            "blockCount": len(expected_blocks),
            "receiptCount": len(cache_receipts),
            "receiptSetSha256": receipt_set_sha256,
            "cacheIdentitySha256": cache_identity["cacheIdentitySha256"],
            "sourceExtraction": source_metrics,
        }
        if source_index is not None:
            metrics["buildingPreprocessing"] = self._chunked_preprocessing_summary(
                job,
                global_plan=global_plan,
                scope_plan=scope_plan,
                source_snapshot_sha256=source_snapshot_sha256,
                source_index=source_index,
                calibration_generation=calibration_generation,
                cache_identity=cache_identity,
                parent_job_id=parent_job_id,
            )
        def mark_artifact_publication() -> None:
            if not coordinator_already_ready:
                self.building_task_store.advance_plan_stage(
                    parent_job_id, stage="artifact_publication"
                )

        result = self._package_map(
            job,
            pack_root,
            archive_path,
            artifact_publication_lease=artifact_publication_lease,
            on_artifact_pending=on_artifact_pending,
            build_metrics=metrics,
            max_archive_bytes=MAX_FINAL_ASSEMBLY_ARCHIVE_BYTES,
            validate_final_artifact=True,
            on_archive_validated=mark_artifact_publication,
            on_phase_progress=on_phase_progress,
            cancellation_check=cancellation_check,
        )
        return result

    def _chunked_preprocessing_summary(
        self,
        job: MapJob,
        *,
        global_plan: GlobalBuildingPlan,
        scope_plan: ScopePlan,
        source_snapshot_sha256: str,
        source_index: Mapping[str, Any],
        calibration_generation: Mapping[str, Any],
        cache_identity: Mapping[str, Any],
        parent_job_id: str,
    ) -> dict[str, Any]:
        """Build the immutable manifest summary for a chunked parent."""

        if self.building_task_store is None:
            raise BuildingTaskStoreError("building task store is required")
        required_source_index_fields = {
            "indexKey",
            "sourceSnapshotSha256",
            "databaseSha256",
            "schemaVersion",
            "algorithmVersion",
            "nodeCount",
            "wayCount",
            "relationCount",
            "relationMemberCount",
        }
        if (
            not required_source_index_fields.issubset(source_index)
            or source_index.get("sourceSnapshotSha256")
            != source_snapshot_sha256
        ):
            raise BuildingScopeError(
                "building_relation_incomplete",
                "chunked source index summary is incomplete or mismatched",
            )
        workload_rows = self.building_task_store.list_workload_receipts(parent_job_id)
        workloads: list[tuple[dict[str, Any], dict[str, Any]]] = []
        for row in workload_rows:
            try:
                value = json.loads(row["workload_json"])
            except (KeyError, TypeError, ValueError, json.JSONDecodeError):
                continue
            if isinstance(value, dict):
                workloads.append((row, value))
        candidate_keys: set[str] = set()
        required_relation_keys: set[str] = set()
        required_way_keys: set[str] = set()
        required_node_keys: set[str] = set()
        for _row, value in workloads:
            for field, target in (
                ("candidateKeys", candidate_keys),
                ("requiredRelationKeys", required_relation_keys),
                ("requiredWayKeys", required_way_keys),
                ("requiredNodeKeys", required_node_keys),
            ):
                target.update(
                    item for item in value.get(field, []) if isinstance(item, str)
                )
        # These sets are keyed by canonical source object identity, so the
        # closure summary remains identical when the same global blocks are
        # reached through a different deterministic partition layout.
        closure_payload = {
            "globalPlanSha256": global_plan.sha256,
            "sourceIndexKey": source_index["indexKey"],
            "candidateKeys": sorted(candidate_keys),
            "requiredRelationKeys": sorted(required_relation_keys),
            "requiredWayKeys": sorted(required_way_keys),
            "requiredNodeKeys": sorted(required_node_keys),
        }
        closure_digest = hashlib.sha256(
            canonical_building_json(closure_payload)
        ).hexdigest()
        counts = {
            "candidateCount": len(candidate_keys),
            "relationCount": len(required_relation_keys),
            "wayCount": len(required_way_keys),
            "nodeCount": len(required_node_keys),
        }
        # The global plan is the parent identity. Its chunk-policy fields are
        # projected into the existing selected-area summary shape so older
        # manifest readers remain compatible.
        global_document = global_plan.document
        global_metrics = global_document["metrics"]
        chunk_policy = global_document["chunkPolicy"]
        scope_summary = {
            "scopePolicyVersion": chunk_policy["policyVersion"],
            "scopePlanSha256": global_plan.sha256,
            "requestedApproximateAreaM2": global_metrics[
                "requestedApproximateAreaM2"
            ],
            "outputAreaM2": global_metrics["outputAreaM2"],
            "sourceAreaM2": global_metrics["sourceAreaM2"],
            "sourceToOutputAreaBasisPoints": global_metrics[
                "sourceToOutputAreaBasisPoints"
            ],
            "outputBlockCount": global_metrics["outputBlockCount"],
            "calibrationCellCount": global_metrics["calibrationCellCount"],
            "calibrationSampleCellCount": global_metrics[
                "calibrationSampleCellCount"
            ],
            "geometryBufferMeters": chunk_policy["geometryBufferMeters"],
            "sourceBoundsE7": global_document["sourceScope"]["boundsE7"],
        }
        calibration_identity = selected_calibration_identity(
            source_snapshot_sha256=source_snapshot_sha256,
            rules_path=(
                self.paths.osm_extract_root / "conf" / "building_height_rules.yaml"
            ),
            scope_plan=global_plan,
        )
        calibration = {
            "calibrationKey": calibration_generation["calibrationKey"],
            "sourceSnapshotSha256": source_snapshot_sha256,
            "rulesSha256": calibration_identity["rulesSha256"],
            "manifestSha256": calibration_generation["manifestSha256"],
            "entrySetSha256": calibration_generation["entrySetSha256"],
            "cellCount": calibration_generation["cellCount"],
            "cellsRequested": calibration_generation["cellCount"],
            "cellsHits": calibration_generation["cellCount"],
            "cellsMisses": 0,
            "cellsRebuilt": 0,
        }
        identity = selected_building_identity(
            source_snapshot_sha256=source_snapshot_sha256,
            rules_path=(
                self.paths.osm_extract_root / "conf" / "building_height_rules.yaml"
            ),
            scope_plan=global_plan,
            calibration_generation=dict(calibration_generation),
        )
        partition_identity = partition_invariant_artifact_identity(
            global_plan_sha256=global_plan.sha256,
            source_snapshot_sha256=source_snapshot_sha256,
            source_index_database_sha256=source_index["databaseSha256"],
            calibration_manifest_sha256=calibration_generation["manifestSha256"],
            cache_identity_sha256=cache_identity["cacheIdentitySha256"],
            receipt_set_sha256=self.building_task_store.receipt_set_sha256(
                parent_job_id
            )
            or "",
        )
        return {
            "mode": "chunked",
            "scope": scope_summary,
            "identity": identity,
            "sourceIndex": {
                key: source_index[key]
                for key in (
                    "indexKey",
                    "sourceSnapshotSha256",
                    "databaseSha256",
                    "schemaVersion",
                    "algorithmVersion",
                    "nodeCount",
                    "wayCount",
                    "relationCount",
                    "relationMemberCount",
                )
                if key in source_index
            },
            "closure": {
                "closurePlanSha256": closure_digest,
                **counts,
                "calibrationCellCount": global_metrics[
                    "calibrationSampleCellCount"
                ],
            },
            "calibration": calibration,
            "blockCacheIdentity": deepcopy(dict(cache_identity)),
            "chunked": {
                "globalPlanSha256": global_plan.sha256,
                "scopePlanSha256": scope_plan.sha256,
                "receiptSetSha256": self.building_task_store.receipt_set_sha256(
                    parent_job_id
                ),
                "partitionInvariantArtifactIdentity": partition_identity,
                "workloadReceiptCount": len(workloads),
            },
        }

    @staticmethod
    def _raise_chunk_split_if_needed(
        exc: BuildingScopeError,
        *,
        task_id: str | None,
        scope_plan: ScopePlan,
    ) -> None:
        if (
            task_id is not None
            and exc.code in _CHUNK_SPLIT_FAILURE_CODES
            and len(scope_plan.output_blocks) > 1
        ):
            raise BuildingChunkSplitRequired(
                exc.code,
                str(exc),
                task_id=task_id,
                blocks=tuple(
                    (block.x, block.y) for block in scope_plan.output_blocks
                ),
            ) from exc

    @staticmethod
    def _materialize_workload_closure(
        scope_plan: ScopePlan,
        workload_receipt: Mapping[str, Any],
        closure_plan_path: Path,
        closure_ids_path: Path,
        source_snapshot_sha256: str,
    ) -> dict[str, Any]:
        """Materialize a previously verified exact workload receipt.

        Workload scans already run the immutable source-index closure query and
        persist every object key plus the closure digest.  Re-running that
        query during the build would add the same multi-minute SQLite walk a
        second time.  Reconstruct the canonical closure document locally,
        verify its digest against the receipt and scope, and only then write
        the ID list consumed by ``osmium getid``.
        """

        if workload_receipt.get("sourceSnapshotSha256") != source_snapshot_sha256:
            raise BuildingScopeError(
                "building_source_snapshot_changed",
                "workload receipt source identity changed",
            )
        required_fields = (
            "sourceIndexKey",
            "candidateKeys",
            "requiredRelationKeys",
            "requiredWayKeys",
            "requiredNodeKeys",
            "calibrationTargetCells",
            "calibrationSampleCells",
            "closurePlanSha256",
        )
        if any(field not in workload_receipt for field in required_fields):
            raise BuildingScopeError(
                "building_workload_receipt_mismatch",
                "workload receipt is missing closure identity fields",
            )
        body = {
            "schemaVersion": 1,
            "scopePlanSha256": scope_plan.sha256,
            "sourceIndexKey": workload_receipt["sourceIndexKey"],
            "sourceSnapshotSha256": source_snapshot_sha256,
            "candidateKeys": list(workload_receipt["candidateKeys"]),
            "requiredRelationKeys": list(workload_receipt["requiredRelationKeys"]),
            "requiredWayKeys": list(workload_receipt["requiredWayKeys"]),
            "requiredNodeKeys": list(workload_receipt["requiredNodeKeys"]),
            "calibrationTargetCells": list(
                workload_receipt["calibrationTargetCells"]
            ),
            "calibrationSampleCells": list(
                workload_receipt["calibrationSampleCells"]
            ),
        }
        closure_sha256 = hashlib.sha256(canonical_building_json(body)).hexdigest()
        if closure_sha256 != workload_receipt["closurePlanSha256"]:
            raise BuildingScopeError(
                "building_workload_receipt_mismatch",
                "workload receipt closure identity does not match the scope",
            )
        closure = {**body, "closurePlanSha256": closure_sha256}
        closure_plan_path.write_bytes(canonical_building_json(closure) + b"\n")
        object_ids = sorted(
            set(closure["requiredRelationKeys"])
            | set(closure["requiredWayKeys"])
            | set(closure["requiredNodeKeys"])
        )
        closure_ids_path.write_text(
            "".join(f"{key}\n" for key in object_ids), encoding="ascii"
        )
        return closure

    def build_building_chunk(
        self,
        job: MapJob,
        *,
        scope_plan: ScopePlan,
        source_pbf: Path,
        source_snapshot_sha256: str,
        source_index_manifest: Path,
        calibration_manifest: Path,
        calibration_generation: Mapping[str, Any],
        workload_receipt: Mapping[str, Any] | None = None,
        task_id: str | None = None,
        worker_id: str | None = None,
        lease_token: str | None = None,
        on_progress=None,
        on_phase_progress=None,
        cancellation_check=None,
    ) -> dict[str, Any]:
        """Execute one bounded building chunk and publish canonical receipts.

        The chunked parent coordinator supplies source-index and calibration
        artifacts once per parent, while closure, conversion, and canonical
        block encoding remain bounded to this child scope.
        """

        self._active_task_command_metrics_cursor = (
            self._command_execution_metrics_cursor()
        )
        if not renderer_has_buildings(renderer_format_version(job.request)):
            raise BuildingScopeError(
                "building_scope_policy_invalid",
                "building chunks require renderer format 3",
            )
        if not isinstance(scope_plan, ScopePlan) or not scope_plan.output_blocks:
            raise BuildingScopeError(
                "building_scope_policy_invalid", "building chunk scope is invalid"
            )
        if any(value is None for value in (task_id, worker_id, lease_token)) and any(
            value is not None for value in (task_id, worker_id, lease_token)
        ):
            raise BuildingScopeError(
                "building_scope_policy_invalid",
                "chunk task publication identity is incomplete",
            )
        if sha256_file(source_pbf) != source_snapshot_sha256:
            raise BuildingScopeError(
                "building_source_snapshot_changed",
                "building source snapshot changed before chunk execution",
            )
        try:
            expected_calibration = selected_calibration_identity(
                source_snapshot_sha256=source_snapshot_sha256,
                rules_path=(
                    self.paths.osm_extract_root / "conf" / "building_height_rules.yaml"
                ),
                scope_plan=scope_plan,
            )
            calibration_generation_document = calibration_generation_from_manifest(
                calibration_manifest,
                source_snapshot_sha256=source_snapshot_sha256,
                calibration_key=expected_calibration["calibrationKey"],
                calibration_identity=expected_calibration,
            )
            if dict(calibration_generation_document) != dict(calibration_generation):
                raise ValueError("calibration generation identity changed")
        except (OSError, TypeError, ValueError, KeyError) as exc:
            raise BuildingScopeError(
                "building_calibration_unavailable",
                "chunk calibration generation is not compatible",
            ) from exc

        chunk_root = (
            self.paths.work_root
            / job.job_id
            / "building-chunks"
            / scope_plan.sha256
        )
        if chunk_root.exists():
            shutil.rmtree(chunk_root)
        chunk_root.mkdir(parents=True, exist_ok=True)
        scope_plan_path = chunk_root / "scope-plan.json"
        scope_plan.write(scope_plan_path)
        clipped_pbf = chunk_root / "clipped.osm.pbf"
        geojson_prefix = chunk_root / "features"
        raw_output_dir = chunk_root / "raw-map"
        closure_plan_path = chunk_root / "building-closure-plan.json"
        closure_ids_path = chunk_root / "building-closure-ids.txt"
        block_cache_identity_path = chunk_root / "building-block-cache-identity.json"
        block_cache_identity = selected_building_block_cache_identity(
            source_snapshot_sha256=source_snapshot_sha256,
            rules_path=(
                self.paths.osm_extract_root / "conf" / "building_height_rules.yaml"
            ),
            scope_plan=scope_plan,
            calibration_generation=dict(calibration_generation_document),
            allow_dense_buildings=self._allow_dense_buildings(job),
            building_pages=self._building_pages_enabled(job),
        )
        block_cache_identity_path.write_bytes(
            canonical_building_json(block_cache_identity) + b"\n"
        )
        try:
            extraction_metrics = self._extract_pbf(
                job,
                source_pbf,
                clipped_pbf,
                bounds=scope_plan.source_bounds,
                force_bounds=True,
                scope_plan=scope_plan,
                source_snapshot_sha256=source_snapshot_sha256,
                cancellation_check=cancellation_check,
            )
        except BuildingScopeError as exc:
            self._raise_chunk_split_if_needed(
                exc, task_id=task_id, scope_plan=scope_plan
            )
            raise
        preprocessing_timings: dict[str, float] = {}
        if workload_receipt is not None:
            started = time.perf_counter()
            closure = self._materialize_workload_closure(
                scope_plan,
                workload_receipt,
                closure_plan_path,
                closure_ids_path,
                source_snapshot_sha256,
            )
            preprocessing_timings["relation_closure"] = round(
                time.perf_counter() - started, 6
            )
            self._emit_phase_progress(
                on_phase_progress,
                unit="relation_closure",
                completed=1,
                total=1,
                total_blocks=len(scope_plan.output_blocks),
                indeterminate=False,
            )
            closure_output = {
                "reusedWorkloadReceipt": True,
                "closurePlanSha256": closure["closurePlanSha256"],
            }
        else:
            try:
                closure_output = self._run_preprocessing_command(
                    [
                        sys.executable,
                        str(
                            self.paths.osm_extract_root
                            / "scripts"
                            / "build_building_closure.py"
                        ),
                        "--source-index-manifest",
                        str(source_index_manifest),
                        "--scope-plan",
                        str(scope_plan_path),
                        "--closure-plan",
                        str(closure_plan_path),
                        "--ids-output",
                        str(closure_ids_path),
                    ],
                    cwd=self.paths.osm_extract_root / "scripts",
                    policy=BUILDING_PREPROCESSING_COMMAND_POLICY,
                    on_phase_progress=on_phase_progress,
                    default_unit="relation_closure",
                    total_blocks=len(scope_plan.output_blocks),
                    timings=preprocessing_timings,
                    cancellation_check=cancellation_check,
                )
            except BuildingScopeError as exc:
                self._raise_chunk_split_if_needed(
                    exc, task_id=task_id, scope_plan=scope_plan
                )
                raise
        try:
            closure = json.loads(closure_plan_path.read_bytes())
        except (OSError, TypeError, ValueError) as exc:
            raise BuildingScopeError(
                "building_relation_incomplete",
                "chunk relation closure did not publish valid metadata",
            ) from exc
        if closure.get("sourceSnapshotSha256") != source_snapshot_sha256:
            raise BuildingScopeError(
                "building_source_snapshot_changed",
                "chunk relation closure source identity changed",
            )
        if workload_receipt is not None:
            for key in (
                "requiredRelationKeys",
                "requiredWayKeys",
                "requiredNodeKeys",
            ):
                if list(closure.get(key, [])) != list(workload_receipt.get(key, [])):
                    raise BuildingScopeError(
                        "building_workload_receipt_mismatch",
                        f"chunk workload receipt {key} does not match closure",
                    )
        if closure.get("requiredRelationKeys") or closure.get("requiredWayKeys") or closure.get("requiredNodeKeys"):
            try:
                self._rehydrate_building_closure(
                    source_pbf,
                    clipped_pbf,
                    closure_ids_path,
                    source_snapshot_sha256,
                    chunk_root,
                    closure_plan=closure_plan_path,
                    source_index_manifest=source_index_manifest,
                    cancellation_check=cancellation_check,
                )
            except BuildingScopeError as exc:
                self._raise_chunk_split_if_needed(
                    exc, task_id=task_id, scope_plan=scope_plan
                )
                raise
        try:
            self._convert_to_geojson(
                job,
                clipped_pbf,
                geojson_prefix,
                bounds=scope_plan.source_bounds,
                source_index_manifest=source_index_manifest,
                scope_plan_path=scope_plan_path,
                building_closure_plan_path=closure_plan_path,
                cancellation_check=cancellation_check,
                parse_building_failures=True,
            )
            feature_metrics = self._extract_features(
                job,
                geojson_prefix,
                raw_output_dir,
                bounds=scope_plan.source_bounds,
                on_progress=on_progress,
                scope_plan_path=scope_plan_path,
                source_index_manifest=source_index_manifest,
                calibration_manifest=calibration_manifest,
                calibration_source_sha256=source_snapshot_sha256,
                building_block_cache_identity_path=block_cache_identity_path,
                on_phase_progress=on_phase_progress,
                planned_scope_marker=scope_plan.summary(),
                cancellation_check=cancellation_check,
            )
        except BuildingScopeError as exc:
            self._raise_chunk_split_if_needed(
                exc, task_id=task_id, scope_plan=scope_plan
            )
            raise
        command_metrics = self._active_task_command_execution_metrics()
        peak_rss_bytes = self._maximum_command_peak_rss(command_metrics)
        if peak_rss_bytes is None:
            extraction_peak = extraction_metrics.get("peakResidentBytes")
            if (
                isinstance(extraction_peak, int)
                and not isinstance(extraction_peak, bool)
                and extraction_peak >= 0
            ):
                peak_rss_bytes = extraction_peak
        result: dict[str, Any] = {
            "scopePlanSha256": scope_plan.sha256,
            "closurePlanSha256": closure.get("closurePlanSha256"),
            "workloadClosurePlanSha256": (
                workload_receipt.get("closurePlanSha256")
                if workload_receipt is not None
                else None
            ),
            "sourceExtraction": extraction_metrics,
            "closureCommand": closure_output,
            "featureMetrics": feature_metrics,
            "commandMetrics": list(command_metrics),
            "phaseTimings": {
                key: round(value, 6) for key, value in preprocessing_timings.items()
            },
        }
        if task_id is not None:
            assert worker_id is not None and lease_token is not None
            result["receipts"] = self.publish_building_chunk_receipts(
                task_id=task_id,
                worker_id=worker_id,
                lease_token=lease_token,
                cache_identity_path=block_cache_identity_path,
                blocks=scope_plan.output_blocks,
                validation_context={
                    "scopePlanSha256": scope_plan.sha256,
                    "closurePlanSha256": closure.get("closurePlanSha256"),
                    "workloadClosurePlanSha256": result[
                        "workloadClosurePlanSha256"
                    ],
                },
            )
            actual_resource = {
                "sourceExtraction": extraction_metrics,
                "featureMetrics": feature_metrics,
                "commandMetrics": list(command_metrics),
            }
            if peak_rss_bytes is not None:
                actual_resource["peakResidentBytes"] = peak_rss_bytes
            result["task"] = self.building_task_store.mark_ready(
                task_id,
                worker_id=worker_id,
                lease_token=lease_token,
                actual_resource=actual_resource,
                phase_timings=result["phaseTimings"],
                peak_rss_bytes=peak_rss_bytes,
            )
        return result

    @staticmethod
    def _freeze_selected_inputs(
        job: MapJob,
        *,
        source_snapshot_sha256: str,
        scope_plan: ScopePlan,
        calibration_generation: dict[str, Any],
    ) -> None:
        frozen = {
            "schemaVersion": 1,
            "sourceSnapshotSha256": source_snapshot_sha256,
            "scopePlan": {
                **scope_plan.document,
                "scopePlanSha256": scope_plan.sha256,
            },
            "calibrationGeneration": deepcopy(calibration_generation),
        }
        previous = job.building_preprocessing_inputs
        if previous is None:
            job.building_preprocessing_inputs = frozen
            return
        if previous.get("sourceSnapshotSha256") != source_snapshot_sha256:
            raise BuildingScopeError(
                "building_source_snapshot_changed",
                "frozen source snapshot changed before retry",
            )
        if previous.get("scopePlan") != frozen["scopePlan"]:
            raise BuildingScopeError(
                "building_scope_policy_invalid",
                "frozen building scope changed before retry",
            )
        if previous.get("calibrationGeneration") != calibration_generation:
            raise BuildingScopeError(
                "building_calibration_unavailable",
                "frozen calibration generation changed before retry",
            )

    def _selected_total_blocks(self, job: MapJob) -> int | None:
        if not self.uses_selected_preprocessing(job):
            return None
        calibration = load_building_calibration_window(
            self.paths.osm_extract_root / "conf" / "building_height_rules.yaml"
        )
        scope_plan = (
            self._plan_chunked_scope(job, calibration)
            if self.uses_chunked_preprocessing(job)
            else self._plan_selected_scope(job, calibration)
        )
        return len(scope_plan.output_blocks)

    @staticmethod
    def _emit_phase_progress(
        callback,
        *,
        unit: str,
        completed: int | None,
        total: int | None,
        total_blocks: int | None,
        indeterminate: bool,
        phase: str = "building_preprocessing",
        estimator_evidence: dict[str, Any] | None = None,
    ) -> None:
        if callback is None:
            return
        progress = {
            "phase": phase,
            "unit": unit,
            "completed": completed,
            "total": total,
            "completedBlocks": 0 if total_blocks is not None else None,
            "totalBlocks": total_blocks,
            "indeterminate": indeterminate,
        }
        if estimator_evidence is not None:
            progress["estimatorEvidence"] = estimator_evidence
        callback(progress)

    def reuse_keys(
        self,
        job: MapJob,
        *,
        on_phase_progress=None,
        cancellation_check=None,
    ) -> MapReuseKeys | None:
        selected_buildings = self.uses_selected_preprocessing(job)
        producer_identity_available = bool(
            re.fullmatch(r"[0-9a-f]{64}", self.producer_build_sha256 or "")
            and re.fullmatch(
                r"sha256:[0-9a-f]{64}",
                self.producer_image_digest or "",
            )
        )
        if not selected_buildings and not producer_identity_available:
            return None
        self._resolve_source_preview_geometry(job)
        source_snapshot_sha256 = job.source_region.checksum
        resolved_source = None
        if selected_buildings:
            self._emit_phase_progress(
                on_phase_progress,
                unit="source_cache_wait",
                completed=None,
                total=None,
                total_blocks=self._selected_total_blocks(job),
                indeterminate=True,
            )
            cache_wait_started = time.monotonic()
            try:
                resolved_source = self._ensure_source_cached(
                    job,
                    cancellation_check=cancellation_check,
                )
            finally:
                observability = getattr(job, "_building_observability", None)
                if observability is None:
                    observability = {}
                    job._building_observability = observability
                observability["cacheWaitMilliseconds"] = (
                    observability.get("cacheWaitMilliseconds", 0)
                    + max(
                        0,
                        int(
                            round(
                                (time.monotonic() - cache_wait_started) * 1_000
                            )
                        ),
                    )
                )
            source_snapshot_sha256 = resolved_source.sha256
        if not re.fullmatch(r"[0-9a-f]{64}", source_snapshot_sha256 or ""):
            resolved_source = resolved_source or self._ensure_source_cached(
                job,
                cancellation_check=cancellation_check,
            )
            source_snapshot_sha256 = resolved_source.sha256
        building_identity = None
        if selected_buildings:
            keys = self._reuse_keys_for_cached_source(
                job,
                resolved_source,
                on_phase_progress=on_phase_progress,
                cancellation_check=cancellation_check,
            )
            return keys if producer_identity_available else None
        return reuse_keys(
            job,
            producer_build_sha256=self.producer_build_sha256,
            producer_image_digest=self.producer_image_digest,
            source_snapshot_sha256=source_snapshot_sha256,
            building_preprocessing_identity=building_identity,
            preview_sha256=self._freeze_preview_identity(job),
            topography_input_identity=self._prepare_topography_reuse_identity(job, cancellation_check),
        )

    def _prepare_topography_reuse_identity(self, job: MapJob, cancellation_check=None) -> dict[str, Any] | None:
        if not request_has_contours(job.request):
            return None
        policy = load_topography_source_policy(self.paths.repo_root)
        if self.deployment_channel == "production" and not all(
            source.production_approved for source in policy.sources
        ):
            raise ValueError("production topography sources have not been approved")

        def cancel() -> None:
            if cancellation_check is not None and cancellation_check():
                raise CommandExecutionCancelled("topography input preparation was cancelled")

        cache = ElevationCache(self.paths.work_root.parent / "topography-cache", cancellation_check=cancel,
                               remote=self.preparation_store)
        terrain_profile = job.request.get("target", {}).get("terrainProfileVersion")
        identity = topography_input_identity(
            policy, cache, job.geometry.bounds.to_list(),
            terrain=terrain_profile in (1, 2), fine_hillshade=terrain_profile == 2,
        )
        job._topography_reuse_identity = identity
        return identity

    def _reuse_keys_for_cached_source(
        self,
        job: MapJob,
        cached_source,
        *,
        on_phase_progress=None,
        cancellation_check=None,
    ) -> MapReuseKeys | None:
        self._resolve_source_preview_geometry(job)
        source_snapshot_sha256 = cached_source.sha256
        frozen_inputs = job.building_preprocessing_inputs
        if (
            frozen_inputs is not None
            and frozen_inputs.get("sourceSnapshotSha256")
            != source_snapshot_sha256
        ):
            raise BuildingScopeError(
                "building_source_snapshot_changed",
                "frozen source snapshot changed before retry",
            )
        building_identity = None
        if (
            renderer_has_buildings(renderer_format_version(job.request))
            and self.building_scope_mode
            in {"selected", "chunked_allowlist", "chunked"}
        ):
            calibration = load_building_calibration_window(
                self.paths.osm_extract_root / "conf" / "building_height_rules.yaml"
            )
            chunked = self.uses_chunked_preprocessing(job)
            scope_plan = (
                self._plan_chunked_scope(job, calibration)
                if chunked
                else self._plan_selected_scope(job, calibration)
            )
            if chunked:
                # Reuse identity preparation can write the calibration cache
                # before build_chunked is entered. Run the complete admission
                # model here as soon as the global plan is available.
                self._admit_chunked_storage(
                    scope_plan,
                    source_pbf=cached_source.path,
                )
            calibration_generation_execution: dict[str, Any] = {}
            phase_context = (
                self._parent_phase_reservation(
                    parent_job_id=job.job_id,
                    phase="source_preparation",
                    worker_id=job.worker_id,
                    worker_capability=self._job_worker_capability(job),
                    cancellation_check=cancellation_check,
                )
                if chunked and job.worker_id
                else nullcontext(cancellation_check)
            )
            with phase_context as phase_cancellation_check:
                _, calibration_generation = (
                    self._ensure_selected_calibration_generation(
                        cached_source.path,
                        source_snapshot_sha256,
                        scope_plan,
                        temporary_parent=self.paths.work_root / job.job_id / "reuse",
                        **(
                            {"on_phase_progress": on_phase_progress}
                            if on_phase_progress is not None
                            else {}
                        ),
                        execution_sink=calibration_generation_execution,
                        cancellation_check=phase_cancellation_check,
                    )
                )
            if job.building_preprocessing_runtime is None:
                job.building_preprocessing_runtime = {
                    "calibrationGeneration": calibration_generation_execution
                }
            if chunked:
                self._freeze_chunked_inputs(
                    job,
                    source_snapshot_sha256=source_snapshot_sha256,
                    global_plan=scope_plan,
                    calibration_generation=calibration_generation,
                )
            else:
                self._freeze_selected_inputs(
                    job,
                    source_snapshot_sha256=source_snapshot_sha256,
                    scope_plan=scope_plan,
                    calibration_generation=calibration_generation,
                )
            building_identity = selected_building_identity(
                source_snapshot_sha256=source_snapshot_sha256,
                rules_path=(
                    self.paths.osm_extract_root
                    / "conf"
                    / "building_height_rules.yaml"
                ),
                scope_plan=scope_plan,
                calibration_generation=calibration_generation,
            )
        return reuse_keys(
            job,
            producer_build_sha256=self.producer_build_sha256,
            producer_image_digest=self.producer_image_digest,
            source_snapshot_sha256=source_snapshot_sha256,
            building_preprocessing_identity=building_identity,
            preview_sha256=self._freeze_preview_identity(job),
            topography_input_identity=self._prepare_topography_reuse_identity(job, cancellation_check),
        )

    @contextmanager
    def exact_reuse_identity_lease(
        self,
        job: MapJob,
        *,
        on_phase_progress=None,
        cancellation_check=None,
    ):
        if re.fullmatch(r"[0-9a-f]{64}", job.source_region.checksum or ""):
            yield self.reuse_keys(
                job,
                on_phase_progress=on_phase_progress,
                cancellation_check=cancellation_check,
            )
            return
        if self.uses_selected_preprocessing(job):
            self._emit_phase_progress(
                on_phase_progress,
                unit="source_cache_wait",
                completed=None,
                total=None,
                total_blocks=self._selected_total_blocks(job),
                indeterminate=True,
            )
        cache_wait_started = time.monotonic()
        try:
            with self.source_cache.verified_lease(
                job.source_region,
                cancellation_check=cancellation_check,
            ) as cached_source:
                cache_wait_milliseconds = max(
                    0,
                    int(round((time.monotonic() - cache_wait_started) * 1_000)),
                )
                observability = getattr(job, "_building_observability", None)
                if observability is None:
                    observability = {}
                    job._building_observability = observability
                observability["cacheWaitMilliseconds"] = (
                    observability.get("cacheWaitMilliseconds", 0)
                    + cache_wait_milliseconds
                )
                job._leased_cached_source = cached_source
                try:
                    yield self._reuse_keys_for_cached_source(
                        job,
                        cached_source,
                        on_phase_progress=on_phase_progress,
                        cancellation_check=cancellation_check,
                    )
                finally:
                    del job._leased_cached_source
        except BaseException:
            observability = getattr(job, "_building_observability", None)
            if observability is not None and "cacheWaitMilliseconds" not in observability:
                observability["cacheWaitMilliseconds"] = max(
                    0,
                    int(round((time.monotonic() - cache_wait_started) * 1_000)),
                )
            raise

    def validate_exact_reuse_candidate(self, job: MapJob, candidate: MapJob) -> bool:
        if (
            candidate.map_id != stable_map_id(candidate)
            or candidate.map_id != stable_map_id(job)
        ):
            return False
        self.paths.work_root.mkdir(parents=True, exist_ok=True)
        if self.artifact_store is not None and any(
            not self.artifact_store.verify(
                artifact.object_key,
                sha256=artifact.sha256,
                expected_bytes=artifact.bytes,
            )
            for artifact in candidate.artifacts
        ):
            return False
        original_map_id = job.map_id
        original_candidate_pack_path = candidate.pack_path
        job.map_id = stable_map_id(job)
        try:
            reuse_root = self.paths.work_root / job.job_id / "exact-reuse"
            reuse_root.mkdir(parents=True, exist_ok=True)
            with tempfile.TemporaryDirectory(
                prefix="exact-reuse-validation-",
                dir=reuse_root,
            ) as temporary:
                archive_record = next((artifact for artifact in candidate.artifacts if artifact.format == ZIP_STORED_FORMAT), None)
                if archive_record is not None and archive_record.bytes > MAX_FINAL_ASSEMBLY_ARCHIVE_BYTES:
                    return False
                archive_path = Path(candidate.pack_path) if candidate.pack_path else None
                if archive_path is not None and archive_path.is_file() and archive_record is not None:
                    if archive_path.stat().st_size != archive_record.bytes or sha256_file(archive_path) != archive_record.sha256:
                        archive_path = None
                elif archive_path is not None and not archive_path.is_file():
                    archive_path = None
                if archive_path is None:
                    if self.artifact_store is None or archive_record is None:
                        return False
                    archive_path = Path(temporary) / "candidate.zip"
                    self.artifact_store.fetch_to(archive_record.object_key, archive_path,
                                                 sha256=archive_record.sha256,
                                                 expected_bytes=archive_record.bytes)
                candidate.pack_path = str(archive_path)
                if request_has_contours(job.request):
                    return self._validate_topography_exact_candidate(
                        job, candidate, archive_path, Path(temporary)
                    )
                # A contour-free map never carries an iPhone companion.
                if any(value.format == TOPOGRAPHY_COMPANION_FORMAT for value in candidate.artifacts):
                    return False
                pack_root = Path(temporary) / "pack"
                manifest = self._stage_subset_pack(job, candidate, pack_root)
                expected_build_identity = build_identity_manifest(
                    candidate, manifest.get("buildingPreprocessing")
                )
                if manifest.get("buildIdentity") != expected_build_identity:
                    return False
                if candidate.build_cache_aliases:
                    base_keys = self._derived_candidate_base_keys(candidate, manifest)
                    if (
                        base_keys is None
                        or candidate.build_cache_aliases != [base_keys.exact]
                        or candidate.build_compatibility_key
                        != base_keys.compatibility
                    ):
                        return False
                build_manifest(
                    job, pack_root, self._pipeline_metadata(),
                    allow_dense_buildings=self._allow_dense_buildings(job),
                    allow_building_pages=self._building_pages_enabled(job),
                )
            return True
        except (OSError, RuntimeError, SubsetReuseUnavailable, ValueError,
                KeyError, TypeError, zipfile.BadZipFile, sqlite3.DatabaseError):
            return False
        finally:
            job.map_id = original_map_id
            candidate.pack_path = original_candidate_pack_path

    def _validate_topography_exact_candidate(
        self, job: MapJob, candidate: MapJob, archive_path: Path, temporary: Path
    ) -> bool:
        inputs = getattr(job, "_topography_reuse_identity", None)
        if not valid_input_identity(inputs) or self.artifact_store is None:
            return False
        archives = [value for value in candidate.artifacts if value.format == ZIP_STORED_FORMAT]
        companions = [value for value in candidate.artifacts if value.format == TOPOGRAPHY_COMPANION_FORMAT]
        if len(archives) != 1 or len(companions) != 1:
            return False
        validate_final_assembly_artifact(archive_path, archives)
        with zipfile.ZipFile(archive_path) as archive:
            manifest = json.loads(archive.read("manifest.json"))
        identity = manifest.get("buildIdentity")
        topography = manifest.get("topography")
        if (
            manifest.get("mapId") != job.map_id
            or manifest.get("target", {}).get("formatVersion") != renderer_format_version(job.request)
            or not isinstance(identity, dict)
            or identity.get("exactKey") != job.build_cache_key
            or identity.get("compatibilityKey") != job.build_compatibility_key
            or not isinstance(topography, dict)
            or topography.get("profileVersion") != TOPOGRAPHY_PROFILE_VERSION
            or topography.get("sourcePolicySha256") != inputs["sourcePolicySha256"]
            or topography.get("qualityMode") != inputs["qualityMode"]
        ):
            return False
        source_receipts = {
            entry.get("id"): entry.get("datasetReceiptSha256")
            for entry in topography.get("sources", [])
            if isinstance(entry, dict)
        }
        if not source_receipts:
            return False
        for source_id, expected in source_receipts.items():
            receipts = sorted(
                (entry for entry in inputs["inputs"] if entry.get("sourceId") == source_id),
                key=lambda entry: (entry.get("cell"), entry.get("sha256")),
            )
            if not receipts or hashlib.sha256(topography_canonical_bytes(receipts)).hexdigest() != expected:
                return False
        companion = companions[0]
        if (
            companion.map_content_receipt != archives[0].manifest_receipt
            or companion.intermediate_sha256 != topography.get("intermediateSha256")
            or companion.source_policy_sha256 != inputs["sourcePolicySha256"]
            or companion.attribution_sha256 != topography.get("attributionSha256")
        ):
            return False
        companion_path = temporary / companion.filename
        self.artifact_store.fetch_to(companion.object_key, companion_path,
                                     sha256=companion.sha256,
                                     expected_bytes=companion.bytes)
        metadata = validate_companion(
            companion_path,
            expected_map_id=job.map_id,
            expected_intermediate=companion.intermediate_sha256,
        )
        return (
            metadata["sourcePolicySha256"] == inputs["sourcePolicySha256"]
            and metadata["attributionSha256"] == topography["attributionSha256"]
        )

    def _derived_candidate_base_keys(
        self,
        candidate: MapJob,
        manifest: dict[str, Any],
    ) -> MapReuseKeys | None:
        summary = manifest.get("buildingPreprocessing")
        preview = manifest.get("preview")
        if (
            self.building_scope_mode != "selected"
            or not renderer_includes_buildings(renderer_format_version(candidate.request))
            or not isinstance(summary, dict)
            or not isinstance(preview, dict)
        ):
            return None
        try:
            calibration = load_building_calibration_window(
                self.paths.osm_extract_root / "conf" / "building_height_rules.yaml"
            )
            scope_plan = self._plan_selected_scope(candidate, calibration)
            calibration_generation = {
                key: summary["calibration"][key]
                for key in (
                    "calibrationKey",
                    "manifestSha256",
                    "entrySetSha256",
                    "cellCount",
                )
            }
            identity = selected_building_identity(
                source_snapshot_sha256=summary["sourceSnapshotSha256"],
                rules_path=(
                    self.paths.osm_extract_root
                    / "conf"
                    / "building_height_rules.yaml"
                ),
                scope_plan=scope_plan,
                calibration_generation=calibration_generation,
            )
            closure = dict(summary["closure"])
            closure.pop("relationRetryCount", None)
            metrics = {
                "mode": "selected",
                "scope": scope_plan.summary(),
                "identity": identity,
                "sourceIndex": summary["sourceIndex"],
                "closure": closure,
                "calibration": summary["calibration"],
            }
            if "attemptScope" in summary:
                metrics["attemptScope"] = summary["attemptScope"]
            if self._building_preprocessing_summary(metrics) != summary:
                return None
            return reuse_keys(
                candidate,
                producer_build_sha256=self.producer_build_sha256,
                producer_image_digest=self.producer_image_digest,
                source_snapshot_sha256=summary["sourceSnapshotSha256"],
                building_preprocessing_identity=identity,
                preview_sha256=preview.get("sha256"),
            )
        except (KeyError, TypeError, ValueError):
            return None

    def build_subset(
        self,
        job: MapJob,
        parent: MapJob,
        *,
        on_status=None,
        on_progress=None,
        on_phase_progress=None,
        on_artifact_pending=None,
        artifact_publication_lease=None,
        cancellation_check=None,
    ) -> MapBuildResult:
        map_id = stable_map_id(job)
        job.map_id = map_id
        attempt_id = re.sub(
            r"[^a-zA-Z0-9_-]",
            "-",
            job.worker_id or f"attempt-{job.attempts}",
        )
        job_dir = self.paths.work_root / job.job_id / attempt_id
        pack_root = job_dir / "pack"
        archive_path = job_dir / f"{map_id}.zip"
        if job_dir.exists():
            shutil.rmtree(job_dir)
        job_dir.mkdir(parents=True)
        if on_status:
            on_status(JobStatus.PACKAGING)
        parent_manifest = self._stage_subset_pack(job, parent, pack_root)
        subset_block_count = sum(1 for _ in pack_root.rglob("*.fmb"))
        self._emit_phase_progress(
            on_phase_progress,
            phase="block_encoding",
            unit="subset_blocks",
            completed=0,
            total=subset_block_count,
            total_blocks=subset_block_count,
            indeterminate=False,
        )
        try:
            build_manifest(
                job, pack_root, self._pipeline_metadata(),
                allow_dense_buildings=self._allow_dense_buildings(job),
                allow_building_pages=self._building_pages_enabled(job),
            )
        except (OSError, RuntimeError, ValueError) as exc:
            raise SubsetReuseUnavailable(
                "parent map renderer composition is invalid"
            ) from exc
        if on_progress:
            on_progress(subset_block_count, subset_block_count)
        build_metrics = self._subset_build_metrics(
            job,
            parent,
            parent_manifest,
            on_phase_progress=on_phase_progress,
            cancellation_check=cancellation_check,
        ) or {}
        self._add_current_building_attempt_metrics(build_metrics, job)
        subset_build_cache_key = build_metrics.pop("subsetBuildCacheKey", None)
        subset_build_cache_alias = build_metrics.pop("subsetBuildCacheAlias", None)
        original_build_cache_key = job.build_cache_key
        original_build_cache_aliases = list(job.build_cache_aliases)
        original_build_identity_derivation = job.build_identity_derivation
        if subset_build_cache_key is not None:
            job.build_cache_key = subset_build_cache_key
        if subset_build_cache_alias is not None:
            job.build_cache_aliases = [subset_build_cache_alias]
            job.build_identity_derivation = build_metrics.pop(
                "subsetBuildIdentityDerivation"
            )
        try:
            return self._package_map(
                job,
                pack_root,
                archive_path,
                artifact_publication_lease=artifact_publication_lease,
                on_artifact_pending=on_artifact_pending,
                build_metrics=build_metrics,
                on_phase_progress=on_phase_progress,
                cancellation_check=cancellation_check,
            )
        except Exception:
            job.build_cache_key = original_build_cache_key
            job.build_cache_aliases = original_build_cache_aliases
            job.build_identity_derivation = original_build_identity_derivation
            raise

    @staticmethod
    def _add_current_building_attempt_metrics(
        build_metrics: dict[str, Any], job: MapJob
    ) -> None:
        runtime_metrics = job.building_preprocessing_runtime or {}
        for timing_name in ("calibrationGeneration", "dependencyValidation"):
            execution = runtime_metrics.get(timing_name)
            if not isinstance(execution, dict):
                continue
            build_metrics.setdefault("buildingPreprocessing", {})[
                f"{timing_name}Execution"
            ] = deepcopy(execution)
            duration = execution.get("durationSeconds")
            if (
                isinstance(duration, (int, float))
                and not isinstance(duration, bool)
                and math.isfinite(float(duration))
                and duration >= 0
            ):
                build_metrics.setdefault("buildingPhaseTimings", {})[
                    timing_name
                ] = float(duration)
        current_observability = getattr(job, "_building_observability", {})
        build_metrics["buildingObservability"] = {
            key: int(current_observability[key])
            for key in (
                "firstProgressMilliseconds",
                "cacheWaitMilliseconds",
            )
            if isinstance(current_observability.get(key), int)
            and not isinstance(current_observability.get(key), bool)
            and current_observability[key] >= 0
        }

    def _subset_build_metrics(
        self,
        job: MapJob,
        parent: MapJob,
        parent_manifest: dict[str, Any],
        *,
        on_phase_progress=None,
        cancellation_check=None,
    ) -> dict[str, Any] | None:
        if (
            self.building_scope_mode != "selected"
            or not renderer_includes_buildings(renderer_format_version(job.request))
        ):
            return None
        parent_summary = parent_manifest.get("buildingPreprocessing")
        parent_build_identity = parent_manifest.get("buildIdentity")
        try:
            expected_parent_build_identity = build_identity_manifest(
                parent,
                parent_summary if isinstance(parent_summary, dict) else None,
            )
        except ValueError as exc:
            raise SubsetReuseUnavailable(
                "parent map build identity is invalid"
            ) from exc
        if (
            not isinstance(parent_summary, dict)
            or not isinstance(parent_build_identity, dict)
            or parent_build_identity != expected_parent_build_identity
            or parent.build_compatibility_key != job.build_compatibility_key
        ):
            raise SubsetReuseUnavailable(
                "parent map preprocessing identity is unavailable"
            )
        cached_source = self._cached_source_for_job(job)
        source_snapshot_sha256 = cached_source.sha256
        calibration = load_building_calibration_window(
            self.paths.osm_extract_root / "conf" / "building_height_rules.yaml"
        )
        scope_plan = self._plan_selected_scope(job, calibration)
        parent_scope_plan = self._plan_selected_scope(parent, calibration)
        try:
            calibration_generation = {
                key: parent_summary["calibration"][key]
                for key in (
                    "calibrationKey",
                    "manifestSha256",
                    "entrySetSha256",
                    "cellCount",
                )
            }
        except (KeyError, TypeError) as exc:
            raise SubsetReuseUnavailable(
                "parent map calibration generation identity is incomplete"
            ) from exc
        try:
            identity = selected_building_identity(
                source_snapshot_sha256=source_snapshot_sha256,
                rules_path=(
                    self.paths.osm_extract_root
                    / "conf"
                    / "building_height_rules.yaml"
                ),
                scope_plan=scope_plan,
                calibration_generation=calibration_generation,
            )
            parent_identity = selected_building_identity(
                source_snapshot_sha256=source_snapshot_sha256,
                rules_path=(
                    self.paths.osm_extract_root
                    / "conf"
                    / "building_height_rules.yaml"
                ),
                scope_plan=parent_scope_plan,
                calibration_generation=calibration_generation,
            )
            parent_closure = dict(parent_summary["closure"])
            parent_closure.pop("relationRetryCount", None)
            parent_metrics = {
                    "mode": "selected",
                    "scope": parent_summary["scope"],
                    "identity": parent_identity,
                    "sourceIndex": parent_summary["sourceIndex"],
                    "closure": parent_closure,
                    "calibration": parent_summary["calibration"],
                }
            if "attemptScope" in parent_summary:
                parent_metrics["attemptScope"] = parent_summary["attemptScope"]
            validated_parent_summary = self._building_preprocessing_summary(
                parent_metrics
            )
        except (KeyError, TypeError, ValueError) as exc:
            raise SubsetReuseUnavailable(
                "parent map preprocessing summary is invalid"
            ) from exc
        if validated_parent_summary != parent_summary:
            raise SubsetReuseUnavailable(
                "parent map preprocessing summary is not canonical"
            )
        parent_expected_keys = reuse_keys(
            parent,
            producer_build_sha256=self.producer_build_sha256,
            producer_image_digest=self.producer_image_digest,
            source_snapshot_sha256=source_snapshot_sha256,
            building_preprocessing_identity=parent_identity,
            preview_sha256=parent_manifest.get("preview", {}).get("sha256"),
        )
        if (
            parent_expected_keys is None
            or parent_expected_keys.exact
            not in {parent.build_cache_key, *parent.build_cache_aliases}
            or parent_expected_keys.compatibility != parent.build_compatibility_key
            or parent_summary.get("identitySha256")
            != parent_identity["identitySha256"]
            or parent_summary.get("scope", {}).get("scopePlanSha256")
            != parent_scope_plan.sha256
        ):
            raise SubsetReuseUnavailable(
                "parent map preprocessing identity does not match its build key"
            )
        expected_keys = reuse_keys(
            job,
            producer_build_sha256=self.producer_build_sha256,
            producer_image_digest=self.producer_image_digest,
            source_snapshot_sha256=source_snapshot_sha256,
            building_preprocessing_identity=identity,
            preview_sha256=self._freeze_preview_identity(job),
        )
        if (
            expected_keys is None
            or expected_keys.exact != job.build_cache_key
            or expected_keys.compatibility != job.build_compatibility_key
        ):
            raise SubsetReuseUnavailable(
                "child map preprocessing identity does not match its build key"
            )
        parent_zip = next(
            (
                artifact
                for artifact in parent.artifacts
                if artifact.format == ZIP_STORED_FORMAT
            ),
            None,
        )
        if parent_zip is None:
            raise SubsetReuseUnavailable("parent ZIP identity is unavailable")
        try:
            dependency_validation_started = time.perf_counter()
            dependency_metrics = self._selected_dependency_metrics(
                cached_source.path,
                source_snapshot_sha256,
                scope_plan,
                calibration_generation,
                temporary_parent=self.paths.work_root / job.job_id / "reuse",
                on_phase_progress=on_phase_progress,
                cancellation_check=cancellation_check,
            )
            dependency_validation_execution = {
                "durationSeconds": round(
                    time.perf_counter() - dependency_validation_started, 6
                )
            }
            if job.building_preprocessing_runtime is None:
                job.building_preprocessing_runtime = {}
            job.building_preprocessing_runtime["dependencyValidation"] = (
                dependency_validation_execution
            )
        except SubsetReuseUnavailable:
            raise
        except (OSError, RuntimeError, ValueError, KeyError) as exc:
            if cancellation_check is not None and cancellation_check():
                raise
            raise SubsetReuseUnavailable(
                "child map dependency metadata is unavailable"
            ) from exc
        subset_derivation = {
            "baseExactKey": expected_keys.exact,
            "strategy": "subset",
            "parentIdentitySha256": parent_summary["identitySha256"],
            "parentZipSha256": parent_zip.sha256,
        }
        return {
            "subsetBuildCacheAlias": expected_keys.exact,
            "subsetBuildIdentityDerivation": subset_derivation,
            "subsetBuildCacheKey": hashlib.sha256(
                canonical_building_json(subset_derivation)
            ).hexdigest(),
            "buildingPreprocessing": {
                "mode": "selected",
                "scope": scope_plan.summary(),
                "identity": identity,
                **dependency_metrics,
            },
            "buildingReuse": {
                "strategy": "subset",
                "parentMapId": parent.map_id,
                "parentIdentitySha256": parent_summary["identitySha256"],
                "parentZipSha256": parent_zip.sha256,
            },
        }

    @staticmethod
    def _topography_selection(job: MapJob) -> dict[str, Any]:
        if job.geometry.geometry is not None:
            return job.geometry.geometry
        bounds = job.geometry.bounds
        return {
            "type": "Polygon",
            "coordinates": [[
                [bounds.min_lon, bounds.min_lat],
                [bounds.max_lon, bounds.min_lat],
                [bounds.max_lon, bounds.max_lat],
                [bounds.min_lon, bounds.max_lat],
                [bounds.min_lon, bounds.min_lat],
            ]],
        }

    @staticmethod
    def _topography_attribution(sample: Mapping[str, Any]) -> bytes:
        from .topography_notices import topography_attribution

        return topography_attribution(sample)

    def _build_topography_pair(
        self,
        job: MapJob,
        pack_root: Path,
        job_dir: Path,
        cancellation_check=None,
    ) -> tuple[dict[str, Any], Path]:
        def cancel() -> None:
            if cancellation_check is not None and cancellation_check():
                raise CommandExecutionCancelled(
                    "topography generation was cancelled"
                )

        policy = load_topography_source_policy(self.paths.repo_root)
        if self.deployment_channel == "production" and not all(
            source.production_approved for source in policy.sources
        ):
            raise ValueError("production topography sources have not been approved")
        cache = ElevationCache(
            self.paths.work_root.parent / "topography-cache",
            cancellation_check=cancel,
            remote=self.preparation_store,
        )
        terrain_profile = job.request.get("target", {}).get("terrainProfileVersion")
        sample = contour_sample(
            policy,
            cache,
            job.geometry.bounds.to_list(),
            maximum_tiles=256,
            terrain=terrain_profile in (1, 2),
            fine_hillshade=terrain_profile == 2,
            terrain_selection=self._topography_selection(job),
            corridor_width_m=job.geometry.corridor_width_m or 0,
        )
        reserved_inputs = getattr(job, "_topography_reuse_identity", None)
        if reserved_inputs is not None and not sample_matches_input_identity(sample, reserved_inputs):
            raise RuntimeError("topography inputs changed after build identity reservation")
        compiled = compile_contours(
            sample,
            self._topography_selection(job),
            corridor_width_m=job.geometry.corridor_width_m or 0,
            cancel=cancel,
        )
        pair_root = job_dir / "topography-pair"
        receipt = assemble_topographic_pack(
            pack_root,
            pair_root,
            job.map_id or stable_map_id(job),
            compiled,
            sample,
            self._topography_attribution(sample),
            cancel=cancel,
            renderer_format_version=renderer_format_version(job.request),
            output_blocks=(
                {(block.x, block.y) for block in nearby_output_blocks(job)}
                if renderer_includes_pois(renderer_format_version(job.request))
                else None
            ),
        )
        generated_vectmap = pair_root / "device" / "VECTMAP"
        current_vectmap = pack_root / "VECTMAP"
        if not generated_vectmap.is_dir() or generated_vectmap.is_symlink():
            raise RuntimeError("topography pair is missing its device map")
        shutil.rmtree(current_vectmap)
        os.replace(generated_vectmap, current_vectmap)
        notice = pair_root / "ATTRIBUTION.txt"
        license_dir = pack_root / "LICENSES"
        license_dir.mkdir(parents=True, exist_ok=True)
        (license_dir / "Elevation-Sources.txt").write_bytes(notice.read_bytes())
        companion = pair_root / receipt["companion"]["filename"]
        return receipt, companion

    def _prepare_topography(
        self,
        job: MapJob,
        pack_root: Path,
        job_dir: Path,
        cancellation_check=None,
    ) -> tuple[dict[str, Any], Path]:
        builder = self.topography_builder or self._build_topography_pair
        return builder(
            job,
            pack_root,
            job_dir,
            cancellation_check=cancellation_check,
        )

    def _package_map(
        self,
        job: MapJob,
        pack_root: Path,
        archive_path: Path,
        *,
        artifact_publication_lease=None,
        on_artifact_pending=None,
        build_metrics: dict[str, Any] | None = None,
        max_archive_bytes: int | None = None,
        validate_final_artifact: bool = False,
        on_archive_validated=None,
        on_phase_progress=None,
        cancellation_check=None,
    ) -> MapBuildResult:
        map_id = job.map_id or stable_map_id(job)
        job.map_id = map_id
        job_dir = archive_path.parent
        packaging_started = time.perf_counter()
        self._resolve_source_preview_geometry(job)
        metrics: dict[str, Any] = dict(build_metrics or {})
        # Subset builds start from their parent's metrics; this map records
        # only the contract and reader features its own manifest declares.
        metrics.pop(COMPATIBILITY_CONTRACT_METRIC, None)
        metrics.pop(STREAM_READER_FEATURES_METRIC, None)
        topography_receipt: dict[str, Any] | None = None
        companion_path: Path | None = None
        if request_has_contours(job.request):
            self._emit_phase_progress(
                on_phase_progress,
                phase="topography_generation",
                unit="artifact_pairs",
                completed=0,
                total=1,
                total_blocks=None,
                indeterminate=True,
            )
            topography_started = time.perf_counter()
            topography_receipt, companion_path = self._prepare_topography(
                job,
                pack_root,
                job_dir,
                cancellation_check=cancellation_check,
            )
            reserved_inputs = getattr(job, "_topography_reuse_identity", None)
            if reserved_inputs is not None and not all(
                topography_receipt.get(field) == reserved_inputs.get(field)
                for field in ("sourcePolicySha256", "qualityMode", "inputs")
            ):
                raise RuntimeError("topography pair changed after build identity reservation")
            metrics["topographyGenerationSeconds"] = (
                time.perf_counter() - topography_started
            )
            metrics["topography"] = {
                key: value
                for key, value in topography_receipt.items()
                if key not in {"inputs", "files", "sources"}
            }
            self._emit_phase_progress(
                on_phase_progress,
                phase="topography_generation",
                unit="artifact_pairs",
                completed=1,
                total=1,
                total_blocks=None,
                indeterminate=False,
            )
        if renderer_includes_pois(renderer_format_version(job.request)):
            from .manifest import collect_map_files
            from .poi_index import build_index, index_path
            def cancel_index() -> None:
                if cancellation_check is not None and cancellation_check():
                    raise CommandExecutionCancelled("POI index generation was cancelled")
            # Fresh/subset assembly only. Exact reuse independently validates the
            # existing signed index instead of repairing it behind its receipt.
            index_bytes = build_index(pack_root, map_id, collect_map_files(pack_root, map_id), cancel=cancel_index)
            destination = pack_root / index_path(map_id)
            destination.parent.mkdir(parents=True, exist_ok=True)
            destination.write_bytes(index_bytes)
        building_preprocessing_summary = self._building_preprocessing_summary(
            metrics.get("buildingPreprocessing")
        )
        # A profile this channel may not publish stays an uncovered map. CI
        # keeps the generation policies inside the contract's channels.
        durable_profile = request_profile(job.request, self.compatibility_contract)
        if durable_profile is not None and not self.compatibility_contract.publishes(
            durable_profile, self.deployment_channel
        ):
            durable_profile = None
        manifest = build_manifest(
            job,
            pack_root,
            self._pipeline_metadata(),
            building_stats=metrics.get("buildingBuild"),
            building_preprocessing=building_preprocessing_summary,
            poi_stats=metrics.get("poiBuild"),
            topography=topography_receipt,
            compatibility=(
                self.compatibility_contract.manifest_marker
                if durable_profile is not None
                else None
            ),
            allow_dense_buildings=self._allow_dense_buildings(job),
            allow_building_pages=self._building_pages_enabled(job),
        )
        if "compatibility" in manifest:
            metrics[COMPATIBILITY_CONTRACT_METRIC] = self.compatibility_contract.contract
        reserved_preview_sha256 = getattr(
            job, "_reserved_preview_sha256", None
        )
        if (
            reserved_preview_sha256 is not None
            and manifest.get("preview", {}).get("sha256")
            != reserved_preview_sha256
        ):
            raise RuntimeError("map preview changed after build identity reservation")
        write_pack_archive(pack_root, manifest, archive_path)
        if max_archive_bytes is not None:
            archive_bytes = archive_path.stat().st_size
            if archive_bytes > max_archive_bytes:
                raise BuildingScopeError(
                    "building_artifact_too_large",
                    "final map archive exceeds the assembly size limit",
                )
        artifacts: list[ArtifactRecord] = []
        packaging_seconds = time.perf_counter() - packaging_started
        if renderer_has_labels(renderer_format_version(job.request)):
            label_phase_timings = metrics.setdefault("labelPhaseTimings", {})
            if isinstance(label_phase_timings, dict):
                label_phase_timings["labelPackaging"] = packaging_seconds
        if renderer_has_buildings(renderer_format_version(job.request)):
            building_phase_timings = metrics.setdefault("buildingPhaseTimings", {})
            if isinstance(building_phase_timings, dict):
                building_phase_timings["packaging"] = packaging_seconds
        if renderer_includes_pois(renderer_format_version(job.request)):
            poi_phase_timings = metrics.setdefault("poiPhaseTimings", {})
            if isinstance(poi_phase_timings, dict):
                poi_phase_timings["packaging"] = packaging_seconds
        zip_sha256 = None
        zip_record = None
        if self.artifact_store is not None or validate_final_artifact:
            hashing_started = time.perf_counter()
            zip_sha256 = sha256_file(archive_path)
            metrics["zipHashingSeconds"] = time.perf_counter() - hashing_started
            zip_key = zip_object_key(map_id, zip_sha256)
            zip_record = ArtifactRecord(
                format=ZIP_STORED_FORMAT,
                media_type=ZIP_MEDIA_TYPE,
                filename=archive_path.name,
                object_key=zip_key,
                bytes=archive_path.stat().st_size,
                sha256=zip_sha256,
                manifest_receipt=manifest_receipt(
                    canonical_stream_manifest_bytes(manifest)
                ),
            )
        if validate_final_artifact:
            assert zip_record is not None
            metrics["finalArtifactValidation"] = validate_final_assembly_artifact(
                archive_path,
                (zip_record,),
            )
        if on_archive_validated is not None:
            on_archive_validated()
        if self.artifact_store is not None:
            assert zip_sha256 is not None and zip_record is not None
            lease = (
                artifact_publication_lease(zip_key)
                if artifact_publication_lease
                else nullcontext()
            )
            with lease:
                if on_artifact_pending:
                    on_artifact_pending(zip_key)
                storage_started = time.perf_counter()
                self.artifact_store.put(
                    archive_path,
                    zip_key,
                    sha256=zip_sha256,
                    media_type=ZIP_MEDIA_TYPE,
                )
            metrics["zipStorageSeconds"] = time.perf_counter() - storage_started
            artifacts.append(zip_record)

            if topography_receipt is not None:
                if companion_path is None or not companion_path.is_file():
                    raise RuntimeError("topography companion is unavailable")
                companion_metadata = topography_receipt.get("companion")
                if not isinstance(companion_metadata, dict):
                    raise RuntimeError("topography companion receipt is invalid")
                companion_sha256 = sha256_file(companion_path)
                if (
                    companion_metadata.get("filename") != companion_path.name
                    or companion_metadata.get("bytes") != companion_path.stat().st_size
                    or companion_metadata.get("sha256") != companion_sha256
                    or zip_record.manifest_receipt is None
                ):
                    raise RuntimeError("topography companion differs from its receipt")
                companion_key = topography_companion_object_key(
                    map_id,
                    zip_record.manifest_receipt,
                    companion_sha256,
                )
                companion_record = ArtifactRecord(
                    format=TOPOGRAPHY_COMPANION_FORMAT,
                    media_type=TOPOGRAPHY_COMPANION_MEDIA_TYPE,
                    filename=companion_path.name,
                    object_key=companion_key,
                    bytes=companion_path.stat().st_size,
                    sha256=companion_sha256,
                    manifest_receipt=zip_record.manifest_receipt,
                    map_content_receipt=zip_record.manifest_receipt,
                    intermediate_sha256=topography_receipt["intermediateSha256"],
                    source_policy_sha256=topography_receipt["sourcePolicySha256"],
                    attribution_sha256=topography_receipt["attributionSha256"],
                )
                lease = (
                    artifact_publication_lease(companion_key)
                    if artifact_publication_lease
                    else nullcontext()
                )
                with lease:
                    if on_artifact_pending:
                        on_artifact_pending(companion_key)
                    storage_started = time.perf_counter()
                    self.artifact_store.put(
                        companion_path,
                        companion_key,
                        sha256=companion_sha256,
                        media_type=TOPOGRAPHY_COMPANION_MEDIA_TYPE,
                    )
                metrics["topographyStorageSeconds"] = (
                    time.perf_counter() - storage_started
                )
                artifacts.append(companion_record)

        if self.map_signer is not None:
            stream_path = job_dir / f"{map_id}.bmap"
            stream_manifest = deepcopy(manifest)
            stream_manifest["producer"] = {
                "buildSha256": self.producer_build_sha256,
                "imageDigest": self.producer_image_digest,
            }
            # Catalog readerRequirements come from the signed files, not the
            # request: a profile-2 map without terrain carries no .fmh.
            reader_features = stream_reader_features(stream_manifest)
            stream_build = write_map_stream_artifact(
                pack_root,
                stream_manifest,
                self.map_signer,
                stream_path,
            )
            stream_key = map_stream_object_key(
                map_id,
                stream_build.signed_manifest_receipt,
                stream_build.signature_key_id,
                self.map_signer.public_key_sha256,
                self.producer_build_sha256,
                self.producer_image_digest,
            )
            lease = (
                artifact_publication_lease(stream_key)
                if artifact_publication_lease
                else nullcontext()
            )
            with lease:
                if on_artifact_pending:
                    on_artifact_pending(stream_key)
                storage_started = time.perf_counter()
                self.artifact_store.put(
                    stream_path,
                    stream_key,
                    sha256=stream_build.sha256,
                    media_type=BIKE_MAP_STREAM_MEDIA_TYPE,
                )
            metrics["streamStorageSeconds"] = time.perf_counter() - storage_started
            metrics.update(
                {f"stream{name[0].upper()}{name[1:]}": value for name, value in stream_build.timings.items()}
            )
            if renderer_has_labels(renderer_format_version(job.request)):
                label_phase_timings = metrics.setdefault("labelPhaseTimings", {})
                if isinstance(label_phase_timings, dict):
                    label_phase_timings["labelSigning"] = stream_build.timings[
                        "signingSeconds"
                    ]
            if renderer_includes_pois(renderer_format_version(job.request)):
                poi_phase_timings = metrics.setdefault("poiPhaseTimings", {})
                if isinstance(poi_phase_timings, dict):
                    poi_phase_timings["signing"] = stream_build.timings[
                        "signingSeconds"
                    ]
            if renderer_includes_buildings(renderer_format_version(job.request)):
                building_phase_timings = metrics.setdefault("buildingPhaseTimings", {})
                if isinstance(building_phase_timings, dict):
                    building_phase_timings["signing"] = stream_build.timings[
                        "signingSeconds"
                    ]
            metrics.update(
                {
                    "streamFileCount": stream_build.file_count,
                    "streamPayloadBytes": stream_build.payload_bytes,
                    "streamArtifactBytes": stream_build.bytes,
                    "streamSignatureKeyId": stream_build.signature_key_id,
                    STREAM_READER_FEATURES_METRIC: list(reader_features),
                }
            )
            artifacts.insert(
                0,
                ArtifactRecord(
                    format=BIKE_MAP_STREAM_FORMAT,
                    media_type=BIKE_MAP_STREAM_MEDIA_TYPE,
                    filename=stream_path.name,
                    object_key=stream_key,
                    bytes=stream_build.bytes,
                    sha256=stream_build.sha256,
                    manifest_receipt=stream_build.manifest_receipt,
                    signed_manifest_receipt=stream_build.signed_manifest_receipt,
                    signature_key_id=stream_build.signature_key_id,
                    signature_key_sha256=self.map_signer.public_key_sha256,
                    producer_build_sha256=self.producer_build_sha256,
                    producer_image_digest=self.producer_image_digest,
                ),
            )
        return MapBuildResult(
            map_id=map_id,
            legacy_archive_path=archive_path,
            artifacts=artifacts,
            artifact_metrics=metrics or None,
            build_cache_key=job.build_cache_key,
            build_cache_aliases=list(job.build_cache_aliases),
            build_identity_derivation=job.build_identity_derivation,
            build_compatibility_key=job.build_compatibility_key,
        )

    @staticmethod
    def _building_preprocessing_summary(value: Any) -> dict[str, Any] | None:
        if not isinstance(value, dict) or value.get("mode") not in {
            "selected",
            "chunked_allowlist",
            "chunked",
        }:
            return None
        try:
            scope = value["scope"]
            identity = value["identity"]
            source_index = value["sourceIndex"]
            closure = value["closure"]
            calibration = value["calibration"]
            block_cache = value.get("blockCacheIdentity")
            chunked = value.get("chunked")
            identity_body = {
                key: item
                for key, item in identity.items()
                if key != "identitySha256"
            }
            block_cache_body = (
                {
                    key: item
                    for key, item in block_cache.items()
                    if key != "cacheIdentitySha256"
                }
                if isinstance(block_cache, dict)
                else None
            )
            if (
                hashlib.sha256(canonical_building_json(identity_body)).hexdigest()
                != identity["identitySha256"]
                or identity["scope"]["scopePlanSha256"]
                != scope["scopePlanSha256"]
                or identity["sourceSnapshotSha256"]
                != source_index["sourceSnapshotSha256"]
                or identity["sourceSnapshotSha256"]
                != calibration["sourceSnapshotSha256"]
                or identity["sourceIndex"]["schemaVersion"]
                != source_index["schemaVersion"]
                or identity["sourceIndex"]["algorithmVersion"]
                != source_index["algorithmVersion"]
                or identity["calibration"]["calibrationKey"]
                != calibration["calibrationKey"]
                or identity["calibration"]["rulesSha256"]
                != calibration["rulesSha256"]
                or identity["calibration"]["manifestSha256"]
                != calibration["manifestSha256"]
                or identity["calibration"]["entrySetSha256"]
                != calibration["entrySetSha256"]
                or identity["calibration"]["generationCellCount"]
                != calibration["cellCount"]
                or (
                    block_cache is not None
                    and (
                        not isinstance(block_cache, dict)
                        or hashlib.sha256(
                            canonical_building_json(block_cache_body)
                        ).hexdigest()
                        != block_cache["cacheIdentitySha256"]
                        or block_cache["sourceSnapshotSha256"]
                        != identity["sourceSnapshotSha256"]
                        or block_cache["rulesSha256"]
                        != identity["calibration"]["rulesSha256"]
                        or block_cache["calibration"]["calibrationKey"]
                        != calibration["calibrationKey"]
                        or block_cache["calibration"]["manifestSha256"]
                        != calibration["manifestSha256"]
                        or block_cache["calibration"]["entrySetSha256"]
                        != calibration["entrySetSha256"]
                    )
                )
            ):
                raise ValueError(
                    "selected building preprocessing identity is inconsistent"
                )
            if value["mode"] in {"chunked_allowlist", "chunked"}:
                if not isinstance(chunked, dict):
                    raise ValueError("chunked building summary is incomplete")
                for key in (
                    "globalPlanSha256",
                    "scopePlanSha256",
                    "receiptSetSha256",
                ):
                    if not re.fullmatch(r"[0-9a-f]{64}", str(chunked.get(key) or "")):
                        raise ValueError("chunked building summary identity is invalid")
                if chunked["globalPlanSha256"] != scope["scopePlanSha256"]:
                    raise ValueError("chunked global plan identity is inconsistent")
                partition_identity = chunked.get(
                    "partitionInvariantArtifactIdentity"
                )
                if partition_identity is not None:
                    validate_partition_invariant_artifact_identity(
                        partition_identity
                    )
            summary = {
                "schemaVersion": 1,
                "identitySha256": identity["identitySha256"],
                "sourceSnapshotSha256": identity["sourceSnapshotSha256"],
                "scope": {
                    key: scope[key]
                    for key in (
                        "scopePolicyVersion",
                        "scopePlanSha256",
                        "requestedApproximateAreaM2",
                        "outputAreaM2",
                        "sourceAreaM2",
                        "sourceToOutputAreaBasisPoints",
                        "outputBlockCount",
                        "calibrationCellCount",
                        "calibrationSampleCellCount",
                        "geometryBufferMeters",
                        "sourceBoundsE7",
                    )
                },
                "sourceIndex": {
                    key: source_index[key]
                    for key in (
                        "indexKey",
                        "sourceSnapshotSha256",
                        "databaseSha256",
                        "schemaVersion",
                        "algorithmVersion",
                        "nodeCount",
                        "wayCount",
                        "relationCount",
                        "relationMemberCount",
                    )
                },
                "closure": {
                    key: closure[key]
                    for key in (
                        "closurePlanSha256",
                        "candidateCount",
                        "relationCount",
                        "wayCount",
                        "nodeCount",
                        "calibrationCellCount",
                    )
                },
                "calibration": {
                    key: calibration[key]
                    for key in (
                        "calibrationKey",
                        "sourceSnapshotSha256",
                        "rulesSha256",
                        "manifestSha256",
                        "entrySetSha256",
                        "cellCount",
                        "cellsRequested",
                        "cellsHits",
                        "cellsMisses",
                        "cellsRebuilt",
                    )
                },
            }
            if block_cache is not None:
                summary["blockCache"] = deepcopy(block_cache)
            if value["mode"] in {"chunked_allowlist", "chunked"}:
                summary["chunked"] = {
                    key: chunked[key]
                    for key in (
                        "globalPlanSha256",
                        "scopePlanSha256",
                        "receiptSetSha256",
                        "partitionInvariantArtifactIdentity",
                    )
                    if key in chunked
                }
            if "attemptScope" in value:
                attempt_scope = value["attemptScope"]
                summary["attemptScope"] = {
                    key: attempt_scope[key]
                    for key in (
                        "scopePlanSha256",
                        "sourceAreaM2",
                        "sourceToOutputAreaBasisPoints",
                        "geometryBufferMeters",
                        "sourceBoundsE7",
                        "closurePlanSha256",
                    )
                }
        except (KeyError, TypeError) as exc:
            raise ValueError("selected building preprocessing metrics are incomplete") from exc
        digest_paths = (
            summary["identitySha256"],
            summary["sourceSnapshotSha256"],
            summary["scope"]["scopePlanSha256"],
            summary["sourceIndex"]["indexKey"],
            summary["sourceIndex"]["sourceSnapshotSha256"],
            summary["sourceIndex"]["databaseSha256"],
            summary["closure"]["closurePlanSha256"],
            summary["calibration"]["calibrationKey"],
            summary["calibration"]["sourceSnapshotSha256"],
            summary["calibration"]["rulesSha256"],
            summary["calibration"]["manifestSha256"],
            summary["calibration"]["entrySetSha256"],
        )
        if "blockCache" in summary:
            digest_paths += (
                summary["blockCache"]["cacheIdentitySha256"],
                summary["blockCache"]["sourceSnapshotSha256"],
                summary["blockCache"]["rulesSha256"],
                summary["blockCache"]["calibration"]["calibrationKey"],
                summary["blockCache"]["calibration"]["manifestSha256"],
                summary["blockCache"]["calibration"]["entrySetSha256"],
            )
        if "chunked" in summary:
            digest_paths += (
                summary["chunked"]["globalPlanSha256"],
                summary["chunked"]["scopePlanSha256"],
                summary["chunked"]["receiptSetSha256"],
            )
        if "attemptScope" in summary:
            digest_paths += (
                summary["attemptScope"]["scopePlanSha256"],
                summary["attemptScope"]["closurePlanSha256"],
            )
        if any(not re.fullmatch(r"[0-9a-f]{64}", str(item)) for item in digest_paths):
            raise ValueError("selected building preprocessing digest is invalid")
        counts = (
            summary["scope"]["requestedApproximateAreaM2"],
            summary["scope"]["outputAreaM2"],
            summary["scope"]["sourceAreaM2"],
            summary["scope"]["sourceToOutputAreaBasisPoints"],
            summary["scope"]["outputBlockCount"],
            summary["scope"]["calibrationCellCount"],
            summary["scope"]["calibrationSampleCellCount"],
            summary["scope"]["geometryBufferMeters"],
            summary["sourceIndex"]["nodeCount"],
            summary["sourceIndex"]["wayCount"],
            summary["sourceIndex"]["relationCount"],
            summary["sourceIndex"]["relationMemberCount"],
            summary["closure"]["candidateCount"],
            summary["closure"]["relationCount"],
            summary["closure"]["wayCount"],
            summary["closure"]["nodeCount"],
            summary["closure"]["calibrationCellCount"],
            summary["calibration"]["cellCount"],
            summary["calibration"]["cellsRequested"],
            summary["calibration"]["cellsHits"],
            summary["calibration"]["cellsMisses"],
            summary["calibration"]["cellsRebuilt"],
        )
        if "blockCache" in summary:
            counts += (
                summary["blockCache"]["schemaVersion"],
                summary["blockCache"]["buildingProfileVersion"],
                summary["blockCache"]["rendererFormatVersion"],
                summary["blockCache"]["fmbVersion"],
                summary["blockCache"]["blockGridVersion"],
                summary["blockCache"]["blockSizeMeters"],
                summary["blockCache"]["geometryBufferMeters"],
                summary["blockCache"]["relationRetryBufferMeters"],
                summary["blockCache"]["maxGeometryBufferMeters"],
                summary["blockCache"]["extractionAlgorithmVersion"],
                summary["blockCache"]["normalizationAlgorithmVersion"],
                summary["blockCache"]["blockEncodingAlgorithmVersion"],
                summary["blockCache"]["sourceIndex"]["schemaVersion"],
                summary["blockCache"]["sourceIndex"]["algorithmVersion"],
                summary["blockCache"]["closureAlgorithmVersion"],
                summary["blockCache"]["calibration"]["algorithmVersion"],
            )
        if "attemptScope" in summary:
            counts += (
                summary["attemptScope"]["sourceAreaM2"],
                summary["attemptScope"]["sourceToOutputAreaBasisPoints"],
                summary["attemptScope"]["geometryBufferMeters"],
            )
        if any(
            isinstance(item, bool) or not isinstance(item, int) or item < 0
            for item in counts
        ):
            raise ValueError("selected building preprocessing count is invalid")
        if (
            summary["scope"]["outputAreaM2"] <= 0
            or summary["scope"]["sourceAreaM2"] <= 0
            or summary["scope"]["outputBlockCount"] <= 0
            or summary["calibration"]["cellCount"] <= 0
            or summary["calibration"]["cellsHits"]
            + summary["calibration"]["cellsMisses"]
            + summary["calibration"]["cellsRebuilt"]
            != summary["calibration"]["cellsRequested"]
        ):
            raise ValueError("selected building preprocessing totals are invalid")
        _validate_integer_only_summary(summary)
        return summary

    def published_archive_path(self, map_id: str, job_id: str) -> Path:
        return self.paths.pack_root / map_id / f"{job_id}.zip"

    def _resolve_source_preview_geometry(self, job: MapJob) -> None:
        resolver = self.source_preview_geometry_resolver
        if (
            getattr(job, "_source_preview_resolution_frozen", False)
            or job.source_region.parts
            or job.source_region.preview_geometry is not None
            or resolver is None
        ):
            job._source_preview_resolution_frozen = True
            return
        try:
            geometry = resolver(job.source_region)
        except SourceResolutionError:
            geometry = None
        finally:
            job._source_preview_resolution_frozen = True
        if isinstance(geometry, dict) and geometry:
            job.source_region = replace(job.source_region, preview_geometry=geometry)

    def _freeze_preview_identity(self, job: MapJob) -> str:
        preview_sha256 = hashlib.sha256(
            render_boundary_preview(
                job.geometry.geometry,
                job.geometry.bounds,
            )
        ).hexdigest()
        previous = getattr(job, "_reserved_preview_sha256", None)
        if previous is None:
            job._reserved_preview_sha256 = preview_sha256
        elif previous != preview_sha256:
            raise RuntimeError("map preview identity changed after reservation")
        return preview_sha256

    def _source_pbf_path(self, job: MapJob) -> Path:
        return self._cached_source_for_job(job).path

    def _cached_source_for_job(self, job: MapJob):
        leased = getattr(job, "_leased_cached_source", None)
        cached = (
            leased
            if leased is not None
            else self._ensure_source_cached(job)
        )
        frozen = job.building_preprocessing_inputs
        if (
            frozen is not None
            and frozen.get("sourceSnapshotSha256") != cached.sha256
        ):
            raise BuildingScopeError(
                "building_source_snapshot_changed",
                "frozen source snapshot changed before selected-area build",
            )
        return cached

    def prepare_combined_source(self, job, store, worker_id, cancellation_check):
        if not job.source_region.parts:
            return
        try:
            self._ensure_source_cached(job, cancellation_check=cancellation_check)
        except UnsafeMerge as exc:
            if (not job.source_region.fallback or job.build_cache_key
                    or job.building_preprocessing_inputs is not None):
                raise
            job.source_region = store.use_source_fallback(
                job.job_id, worker_id=worker_id, reason=str(exc),
            ).source_region

    def _ensure_source_cached(self, job: MapJob, *, cancellation_check=None):
        minimum_free_bytes = self._configured_building_storage_bytes(
            "MAP_PLATFORM_BUILDING_STORAGE_RESERVE_BYTES",
            DEFAULT_BUILDING_STORAGE_RESERVE_BYTES,
        )
        try:
            if job.source_region.parts:
                return self.source_cache.ensure_combined(
                    job.source_region, cancellation_check=cancellation_check,
                    minimum_free_bytes=minimum_free_bytes,
                    run=lambda args: self._run_command(
                        args, policy=GENERIC_EXTRACTION_COMMAND_POLICY, cancellation_check=cancellation_check,
                    ),
                )
            return self.source_cache.ensure(
                job.source_region,
                cancellation_check=cancellation_check,
                minimum_free_bytes=minimum_free_bytes,
            )
        except SourceCacheStorageError as exc:
            raise BuildingScopeError(
                "building_storage_admission",
                str(exc),
            ) from exc

    def _run_command(
        self,
        args: list[str],
        *,
        policy: CommandExecutionPolicy,
        cwd: Path | None = None,
        cancellation_check=None,
    ) -> str:
        kwargs: dict[str, Any] = {"cwd": cwd} if cwd is not None else {}
        if isinstance(self.runner, CommandRunner):
            kwargs["policy"] = policy
            if cancellation_check is not None:
                kwargs["cancellation_check"] = cancellation_check
        return self.runner.run(args, **kwargs)

    @staticmethod
    def _sanitize_command_execution_metrics(
        raw: Mapping[str, Any] | None,
    ) -> dict[str, Any]:
        if not isinstance(raw, Mapping):
            return {}
        metrics: dict[str, Any] = {}
        sequence = raw.get("sequence")
        if (
            isinstance(sequence, int)
            and not isinstance(sequence, bool)
            and sequence > 0
        ):
            metrics["sequence"] = sequence
        executable = raw.get("executable")
        if isinstance(executable, str) and executable:
            metrics["executable"] = Path(executable).name[:128]
        wall_seconds = raw.get("wallSeconds")
        if (
            isinstance(wall_seconds, (int, float))
            and not isinstance(wall_seconds, bool)
            and math.isfinite(float(wall_seconds))
            and wall_seconds >= 0
        ):
            metrics["wallSeconds"] = round(float(wall_seconds), 6)
        max_idle_seconds = raw.get("maxIdleSeconds")
        if (
            isinstance(max_idle_seconds, (int, float))
            and not isinstance(max_idle_seconds, bool)
            and math.isfinite(float(max_idle_seconds))
            and max_idle_seconds >= 0
        ):
            metrics["maxIdleSeconds"] = round(float(max_idle_seconds), 6)
        for key in (
            "rawOutputBytes",
            "retainedOutputBytes",
            "truncatedOutputBytes",
            "truncatedProgressBytes",
            "truncatedProgressRecords",
        ):
            value = raw.get(key)
            if (
                isinstance(value, int)
                and not isinstance(value, bool)
                and value >= 0
            ):
                metrics[key] = value
        output_truncated = raw.get("outputTruncated")
        if isinstance(output_truncated, bool):
            metrics["outputTruncated"] = output_truncated
        termination_reason = raw.get("terminationReason")
        if isinstance(termination_reason, str) and termination_reason in {
            "completed",
            "wall_timeout",
            "idle_timeout",
            "cancelled",
            "callback_error",
            "exit_nonzero",
        }:
            metrics["terminationReason"] = termination_reason
        exit_status = raw.get("exitStatus")
        if (
            exit_status is None
            or isinstance(exit_status, int)
            and not isinstance(exit_status, bool)
        ):
            metrics["exitStatus"] = exit_status
        policy = raw.get("policy")
        if isinstance(policy, str) and re.fullmatch(r"[a-z][a-z0-9_]{0,63}", policy):
            metrics["policy"] = policy
        peak_resident_bytes = raw.get("peakResidentBytes")
        if (
            isinstance(peak_resident_bytes, int)
            and not isinstance(peak_resident_bytes, bool)
            and peak_resident_bytes >= 0
        ):
            metrics["peakResidentBytes"] = peak_resident_bytes
        raw_memory_events = raw.get("memoryEventsDelta")
        if isinstance(raw_memory_events, Mapping):
            memory_events = {
                key: value
                for key, value in sorted(raw_memory_events.items())
                if isinstance(key, str)
                and re.fullmatch(r"[a-z0-9_]{1,64}", key)
                and isinstance(value, int)
                and not isinstance(value, bool)
                and value >= 0
            }
            if memory_events:
                metrics["memoryEventsDelta"] = memory_events
        return metrics

    def _last_command_execution_metrics(self) -> dict[str, Any]:
        return self._sanitize_command_execution_metrics(
            getattr(self.runner, "last_execution_metrics", None)
        )

    def _command_execution_metrics_cursor(self) -> int | None:
        cursor_method = getattr(self.runner, "execution_metrics_cursor", None)
        if not callable(cursor_method):
            return None
        try:
            cursor = cursor_method()
        except (RuntimeError, TypeError, ValueError):
            return None
        if (
            isinstance(cursor, int)
            and not isinstance(cursor, bool)
            and cursor >= 0
        ):
            return cursor
        return None

    def _command_execution_metrics_since(
        self,
        cursor: int | None,
    ) -> tuple[dict[str, Any], ...]:
        if cursor is not None:
            history_method = getattr(
                self.runner, "execution_metrics_since", None
            )
            if not callable(history_method):
                return ()
            try:
                raw_history = history_method(cursor)
            except (RuntimeError, TypeError, ValueError):
                return ()
            if not isinstance(raw_history, (list, tuple)):
                return ()
            return tuple(
                metrics
                for raw in raw_history
                if (
                    metrics := self._sanitize_command_execution_metrics(raw)
                )
            )
        last = self._last_command_execution_metrics()
        return (last,) if last else ()

    def _active_task_command_execution_metrics(
        self,
    ) -> tuple[dict[str, Any], ...]:
        return self._command_execution_metrics_since(
            self._active_task_command_metrics_cursor
        )

    @staticmethod
    def _maximum_command_peak_rss(
        metrics: Iterable[Mapping[str, Any]],
    ) -> int | None:
        peaks = [
            value
            for metric in metrics
            if isinstance(metric, Mapping)
            and isinstance((value := metric.get("peakResidentBytes")), int)
            and not isinstance(value, bool)
            and value >= 0
        ]
        return max(peaks) if peaks else None

    def _extract_pbf(
        self,
        job: MapJob,
        source_pbf: Path,
        clipped_pbf: Path,
        *,
        bounds=None,
        force_bounds: bool = False,
        scope_plan: ScopePlan | None = None,
        source_snapshot_sha256: str | None = None,
        cancellation_check=None,
    ) -> dict[str, Any]:
        bounds = bounds or job.geometry.bounds
        extraction_metrics: dict[str, Any] = {"schemaVersion": 1}
        extraction_option = (
            ["--option=types=multipolygon,building"]
            if renderer_has_buildings(renderer_format_version(job.request))
            else []
        )
        source_shards: tuple[Path, ...] = ()
        if (source_snapshot_sha256 is not None
                and (self.source_shard_mode == "prefer-prepared"
                     or (self.source_shard_mode == "prepared-only"
                         and self._prepared_source_required(source_snapshot_sha256)))):
            shard_rectangles = (
                tuple(
                    (x_to_lon(rectangle[0]), y_to_lat(rectangle[1]),
                     x_to_lon(rectangle[2]), y_to_lat(rectangle[3]))
                    for rectangle in scope_plan.document["sourceScope"]["rectanglesMeters"]
                ) if scope_plan is not None else (
                    (bounds.min_lon, bounds.min_lat, bounds.max_lon, bounds.max_lat),
                )
            )
            try:
                source_shards = select_shards(
                    self.paths.building_cache_root, source_snapshot_sha256, shard_rectangles,
                )
            except NoShardCoverageError as exc:
                if self.source_shard_mode != "prefer-prepared":
                    raise BuildingScopeError(
                        "building_source_shards_unavailable", "prepared source shards are unavailable",
                    ) from exc
                extraction_metrics["sourceShardFallback"] = "not_covered"
            except (OSError, TypeError, ValueError) as exc:
                raise BuildingScopeError(
                    "building_source_shards_unavailable", "prepared source shards are unavailable",
                ) from exc
            if source_shards:
                extraction_metrics["sourceShardCount"] = len(source_shards)
                extraction_metrics["sourceShardBytes"] = sum(path.stat().st_size for path in source_shards)
                if len(source_shards) == 1:
                    source_pbf = source_shards[0]
                else:
                    merged_source = clipped_pbf.parent / "selected-source-shards.osm.pbf"
                    self._run_command(
                        ["osmium", "merge", *(str(path) for path in source_shards),
                         "-o", str(merged_source), "--overwrite"],
                        policy=GENERIC_EXTRACTION_COMMAND_POLICY,
                        cancellation_check=cancellation_check,
                    )
                    source_pbf = merged_source
        if scope_plan is not None:
            if source_snapshot_sha256 is None:
                raise ValueError("plan-aware extraction requires a source identity")
            if not source_shards and sha256_file(source_pbf) != source_snapshot_sha256:
                raise BuildingScopeError(
                    "building_source_snapshot_changed",
                    "source snapshot changed before selected-area extraction",
                )
            original_rectangles = scope_plan.document["sourceScope"][
                "rectanglesMeters"
            ]
            coalesced_rectangles = _coalesce_projected_rectangles(
                original_rectangles
            )
            extraction_metrics.update(
                {
                    "inputRectangleCount": len(original_rectangles),
                    "coalescedRectangleCount": len(coalesced_rectangles),
                }
            )
            part_paths: list[Path] = []
            if len(coalesced_rectangles) == 1:
                min_x, min_y, max_x, max_y = coalesced_rectangles[0]
                args = [
                    "osmium",
                    "extract",
                    "--strategy=smart",
                    *extraction_option,
                    "-b",
                    ",".join(
                        str(value)
                        for value in (
                            x_to_lon(min_x),
                            y_to_lat(min_y),
                            x_to_lon(max_x),
                            y_to_lat(max_y),
                        )
                    ),
                    str(source_pbf),
                    "-o",
                    str(clipped_pbf),
                    "--overwrite",
                ]
            else:
                part_root = clipped_pbf.parent / "source-scope-parts"
                if part_root.exists():
                    shutil.rmtree(part_root)
                part_root.mkdir()
                extracts = []
                for index, (min_x, min_y, max_x, max_y) in enumerate(
                    coalesced_rectangles
                ):
                    name = f"part-{index:05d}.osm.pbf"
                    part_paths.append(part_root / name)
                    extracts.append(
                        {
                            "output": name,
                            "output_format": "pbf",
                            "bbox": [
                                x_to_lon(min_x),
                                y_to_lat(min_y),
                                x_to_lon(max_x),
                                y_to_lat(max_y),
                            ],
                        }
                    )
                config_path = clipped_pbf.parent / "source-scope-extract.json"
                config_path.write_text(
                    json.dumps(
                        {
                            "directory": str(part_root),
                            "extracts": extracts,
                        },
                        sort_keys=True,
                        separators=(",", ":"),
                    ),
                    encoding="utf-8",
                )
                args = [
                    "osmium",
                    "extract",
                    "--strategy=smart",
                    *extraction_option,
                    "--config",
                    str(config_path),
                    str(source_pbf),
                    "--overwrite",
                ]
        else:
            args = [
                "osmium", "extract", "--strategy=smart", *extraction_option,
                "-b",
                f"{bounds.min_lon},{bounds.min_lat},{bounds.max_lon},{bounds.max_lat}",
                str(source_pbf), "-o", str(clipped_pbf), "--overwrite",
            ]
        if (
            scope_plan is None
            and not force_bounds
            and job.geometry.geometry
            and job.geometry.mode.value == "custom_polygon"
        ):
            polygon_path = clipped_pbf.parent / "clip.geojson"
            polygon_path.write_text(json.dumps(job.geometry.geometry))
            args = [
                "osmium",
                "extract",
                "--strategy=smart",
                "-p",
                str(polygon_path),
                str(source_pbf),
                "-o",
                str(clipped_pbf),
                "--overwrite",
            ]
        self._run_command(
            args,
            policy=GENERIC_EXTRACTION_COMMAND_POLICY,
            cancellation_check=cancellation_check,
        )
        extract_command_metrics = self._last_command_execution_metrics()
        if extract_command_metrics:
            extraction_metrics["extractCommand"] = extract_command_metrics
        if scope_plan is not None and part_paths:
            self._run_command(
                [
                    "osmium",
                    "merge",
                    *(str(path) for path in part_paths),
                    "-o",
                    str(clipped_pbf),
                    "--overwrite",
                ],
                policy=GENERIC_EXTRACTION_COMMAND_POLICY,
                cancellation_check=cancellation_check,
            )
            merge_command_metrics = self._last_command_execution_metrics()
            if merge_command_metrics:
                extraction_metrics["mergeCommand"] = merge_command_metrics
        if source_shards:
            try:
                if source_shards != select_shards(
                    self.paths.building_cache_root, source_snapshot_sha256, shard_rectangles,
                ):
                    raise ValueError("source shard selection changed")
            except (OSError, TypeError, ValueError) as exc:
                clipped_pbf.unlink(missing_ok=True)
                raise BuildingScopeError(
                    "building_source_shards_unavailable", "prepared source shards changed during extraction",
                ) from exc
        elif scope_plan is not None:
            if sha256_file(source_pbf) != source_snapshot_sha256:
                clipped_pbf.unlink(missing_ok=True)
                raise BuildingScopeError(
                    "building_source_snapshot_changed",
                    "source snapshot changed during selected-area extraction",
                )
        if clipped_pbf.is_file():
            extraction_metrics["outputBytes"] = clipped_pbf.stat().st_size
        command_metrics = [
            value
            for key in ("extractCommand", "mergeCommand")
            if isinstance((value := extraction_metrics.get(key)), dict)
        ]
        peak_values = [
            value["peakResidentBytes"]
            for value in command_metrics
            if isinstance(value.get("peakResidentBytes"), int)
        ]
        if peak_values:
            extraction_metrics["peakResidentBytes"] = max(peak_values)
        wall_values = [
            value["wallSeconds"]
            for value in command_metrics
            if isinstance(value.get("wallSeconds"), (int, float))
        ]
        if wall_values:
            extraction_metrics["commandWallSeconds"] = round(
                sum(wall_values), 6
            )
        return extraction_metrics

    def _run_preprocessing_command(
        self,
        args: list[str],
        *,
        cwd: Path,
        policy: CommandExecutionPolicy,
        on_phase_progress,
        default_unit: str,
        total_blocks: int,
        timings: dict[str, float] | None = None,
        cancellation_check=None,
    ) -> str:
        command_started = time.perf_counter()
        self._emit_phase_progress(
            on_phase_progress,
            unit=default_unit,
            completed=0,
            total=1,
            total_blocks=total_blocks,
            indeterminate=False,
        )

        def handle_output(line: str) -> None:
            progress = parse_building_preprocess_progress(line)
            if progress is None:
                return
            self._emit_phase_progress(
                on_phase_progress,
                unit=progress["unit"],
                completed=progress["completed"],
                total=progress["total"],
                total_blocks=total_blocks,
                indeterminate=progress["indeterminate"],
            )

        try:
            if (
                (on_phase_progress is not None or cancellation_check is not None)
                and hasattr(self.runner, "run_streaming")
            ):
                streaming_kwargs = {
                    "cwd": cwd,
                    "on_output": handle_output,
                }
                if isinstance(self.runner, CommandRunner):
                    streaming_kwargs["policy"] = policy
                if cancellation_check is not None:
                    streaming_kwargs["cancellation_check"] = cancellation_check
                output = self.runner.run_streaming(args, **streaming_kwargs)
            else:
                run_kwargs = {"cwd": cwd}
                if isinstance(self.runner, CommandRunner):
                    run_kwargs["policy"] = policy
                output = self.runner.run(args, **run_kwargs)
                if on_phase_progress is not None:
                    for line in output.splitlines():
                        handle_output(line)
        except subprocess.CalledProcessError as exc:
            command_output = "\n".join(
                value
                for value in (
                    getattr(exc, "stdout", None),
                    getattr(exc, "stderr", None),
                    getattr(exc, "output", None),
                )
                if isinstance(value, str)
            )
            failure = parse_building_failure(command_output)
            if failure is not None:
                raise BuildingScopeError(
                    failure["code"],
                    failure["message"],
                    diagnostic=failure.get("diagnostic"),
                ) from exc
            default_code = (
                "building_calibration_unavailable"
                if default_unit.startswith("calibration")
                else "building_relation_incomplete"
            )
            raise BuildingScopeError(
                default_code,
                f"{default_unit} preprocessing failed",
            ) from exc
        except (CommandExecutionCancelled, CommandExecutionTimeout):
            self._cleanup_interrupted_source_index(
                args,
                cwd=cwd,
                default_unit=default_unit,
            )
            raise
        except RuntimeError:
            if cancellation_check is not None and cancellation_check():
                self._cleanup_interrupted_source_index(
                    args,
                    cwd=cwd,
                    default_unit=default_unit,
                )
            raise
        self._emit_phase_progress(
            on_phase_progress,
            unit=default_unit,
            completed=1,
            total=1,
            total_blocks=total_blocks,
            indeterminate=False,
        )
        if timings is not None:
            timings[default_unit] = timings.get(default_unit, 0.0) + (
                time.perf_counter() - command_started
            )
        return output

    def _cleanup_interrupted_source_index(
        self,
        args: list[str],
        *,
        cwd: Path,
        default_unit: str,
    ) -> None:
        """Remove unpublished persistent scan files after a killed indexer."""
        if default_unit != "source_index":
            return
        try:
            cache_root = args[args.index("--cache-root") + 1]
            source_sha256 = args[args.index("--source-sha256") + 1]
        except (ValueError, IndexError):
            return
        cleanup_script = cwd / "build_building_source_index.py"
        if not cleanup_script.is_file():
            return
        try:
            CommandRunner().run(
                [
                    sys.executable,
                    str(cleanup_script),
                    "--source-sha256",
                    source_sha256,
                    "--cache-root",
                    cache_root,
                    "--cleanup-unpublished",
                    "--lock-timeout-seconds",
                    "5",
                ],
                policy=VERIFICATION_COMMAND_POLICY,
                cwd=cwd,
            )
        except (OSError, RuntimeError, subprocess.CalledProcessError):
            # The next builder also removes stale scans under the same lock.
            pass

    def _ensure_selected_calibration_generation(
        self,
        source_pbf: Path,
        source_snapshot_sha256: str,
        scope_plan: ScopePlan,
        *,
        temporary_parent: Path,
        on_phase_progress=None,
        execution_sink: dict[str, Any] | None = None,
        cancellation_check=None,
    ) -> tuple[Path, dict[str, Any]]:
        generation_started = time.perf_counter()
        self.paths.work_root.mkdir(parents=True, exist_ok=True)
        scripts_root = self.paths.osm_extract_root / "scripts"
        calibration_identity = selected_calibration_identity(
            source_snapshot_sha256=source_snapshot_sha256,
            rules_path=(
                self.paths.osm_extract_root / "conf" / "building_height_rules.yaml"
            ),
            scope_plan=scope_plan,
        )
        sealed_manifest_path = calibration_generation_manifest_path(
            self.paths.building_cache_root,
            calibration_identity,
        )
        if (self._prepared_source_required(source_snapshot_sha256)
                and self.prepared_source_catalog is not None
                and not sealed_manifest_path.is_file()):
            self.prepared_source_catalog.restore_calibration(
                self.paths.building_cache_root, calibration_identity,
                max_bytes=self._prepared_source_restore_limit(),
            )
        if not self._prepared_source_required(source_snapshot_sha256):
            try:
                generation = calibration_generation_from_manifest(
                    sealed_manifest_path,
                    source_snapshot_sha256=source_snapshot_sha256,
                    calibration_key=calibration_identity["calibrationKey"],
                    calibration_identity=calibration_identity,
                )
            except ValueError:
                pass
            else:
                self._emit_phase_progress(
                    on_phase_progress,
                    unit="calibration_cache",
                    completed=1,
                    total=1,
                    total_blocks=len(scope_plan.output_blocks),
                    indeterminate=False,
                )
                if execution_sink is not None:
                    execution_sink.update(
                        {
                            "cacheOutcome": "hit",
                            "cellsRequested": generation["cellCount"],
                            "cellsHits": generation["cellCount"],
                            "cellsMisses": 0,
                            "cellsRebuilt": 0,
                            "durationSeconds": round(
                                time.perf_counter() - generation_started, 6
                            ),
                        }
                    )
                return sealed_manifest_path, generation
        temporary_parent.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(
            prefix="building-calibration-generation-",
            dir=temporary_parent,
        ) as temporary:
            temporary_root = Path(temporary)
            scope_path = temporary_root / "scope-plan.json"
            result_path = temporary_root / "calibration-result.json"
            scope_plan.write(scope_path)
            command_timings: dict[str, float] = {}
            self._run_preprocessing_command(
                [
                    sys.executable,
                    str(scripts_root / "build_building_calibration.py"),
                    "--source-pbf",
                    str(source_pbf),
                    "--source-sha256",
                    source_snapshot_sha256,
                    "--rules",
                    str(
                        self.paths.osm_extract_root
                        / "conf"
                        / "building_height_rules.yaml"
                    ),
                    "--scope-plan",
                    str(scope_path),
                    "--cache-root",
                    str(self.paths.building_cache_root),
                    "--result-json",
                    str(result_path),
                    "--full-precompute",
                    *self._source_preparation_flags(source_snapshot_sha256),
                ],
                cwd=scripts_root,
                policy=BUILDING_CALIBRATION_COMMAND_POLICY,
                on_phase_progress=on_phase_progress,
                default_unit="calibration_cells",
                total_blocks=len(scope_plan.output_blocks),
                timings=command_timings,
                cancellation_check=cancellation_check,
            )
            try:
                result = json.loads(result_path.read_bytes())
                manifest_path = Path(result["manifestPath"])
                generation = calibration_generation_from_manifest(
                    manifest_path,
                    source_snapshot_sha256=source_snapshot_sha256,
                    calibration_key=result.get("calibrationKey"),
                    calibration_identity=calibration_identity,
                )
            except (OSError, TypeError, ValueError, KeyError) as exc:
                raise BuildingScopeError(
                    "building_calibration_unavailable",
                    "sealed building calibration generation is unavailable",
                ) from exc
            if execution_sink is not None:
                public_result = {
                    key: value
                    for key, value in result.items()
                    if key != "manifestPath"
                }
                execution_sink.update(public_result)
                execution_sink["cacheOutcome"] = (
                    "rebuilt"
                    if public_result.get("cellsMisses", 0)
                    or public_result.get("cellsRebuilt", 0)
                    else "filled_by_peer"
                )
                execution_sink["commandSeconds"] = round(
                    command_timings.get("calibration_cells", 0.0), 6
                )
                execution_sink["durationSeconds"] = round(
                    time.perf_counter() - generation_started, 6
                )
        return manifest_path, generation

    def _prepare_selected_building_inputs(
        self,
        source_pbf: Path,
        clipped_pbf: Path,
        source_snapshot_sha256: str,
        scope_plan_path: Path,
        job_dir: Path,
        *,
        expected_calibration_generation: dict[str, Any],
        on_phase_progress=None,
        cancellation_check=None,
    ) -> tuple[Path, Path, dict[str, Any]]:
        scripts_root = self.paths.osm_extract_root / "scripts"
        cache_root = self.paths.building_cache_root
        source_index_result = job_dir / "source-index-result.json"
        calibration_result = job_dir / "calibration-result.json"
        closure_plan = job_dir / "building-closure-plan.json"
        closure_ids = job_dir / "building-closure-ids.txt"
        scope_document = json.loads(scope_plan_path.read_bytes())
        total_blocks = len(scope_document["outputBlocks"])
        preprocessing_timings: dict[str, float] = {}
        self._restore_prepared_source_index(source_snapshot_sha256)
        self._run_preprocessing_command(
            [
                sys.executable,
                str(scripts_root / "build_building_source_index.py"),
                "--source-pbf", str(source_pbf),
                "--source-sha256", source_snapshot_sha256,
                "--cache-root", str(cache_root),
                "--result-json", str(source_index_result),
                *self._source_preparation_flags(source_snapshot_sha256),
            ],
            cwd=scripts_root,
            policy=SOURCE_INDEX_COMMAND_POLICY,
            on_phase_progress=on_phase_progress,
            default_unit="source_index",
            total_blocks=total_blocks,
            timings=preprocessing_timings,
            cancellation_check=cancellation_check,
        )
        try:
            source_index = json.loads(source_index_result.read_bytes())
            source_index_manifest = Path(source_index.pop("manifestPath"))
        except (OSError, TypeError, ValueError, KeyError) as exc:
            raise BuildingScopeError(
                "building_relation_incomplete",
                "building source index did not publish valid metadata",
            ) from exc
        if (
            source_index.get("sourceSnapshotSha256") != source_snapshot_sha256
            or not source_index_manifest.is_file()
        ):
            raise BuildingScopeError(
                "building_relation_incomplete",
                "building source index identity is invalid",
            )
        self._run_preprocessing_command(
            [
                sys.executable,
                str(scripts_root / "build_building_closure.py"),
                "--source-index-manifest", str(source_index_manifest),
                "--scope-plan", str(scope_plan_path),
                "--closure-plan", str(closure_plan),
                "--ids-output", str(closure_ids),
            ],
            cwd=scripts_root,
            policy=BUILDING_PREPROCESSING_COMMAND_POLICY,
            on_phase_progress=on_phase_progress,
            default_unit="relation_closure",
            total_blocks=total_blocks,
            timings=preprocessing_timings,
            cancellation_check=cancellation_check,
        )
        try:
            closure = json.loads(closure_plan.read_bytes())
            required_count = sum(
                len(closure[key])
                for key in (
                    "requiredRelationKeys", "requiredWayKeys", "requiredNodeKeys"
                )
            )
        except (OSError, TypeError, ValueError, KeyError) as exc:
            raise BuildingScopeError(
                "building_relation_incomplete",
                "building closure did not publish valid metadata",
            ) from exc
        if (
            closure.get("sourceSnapshotSha256") != source_snapshot_sha256
            or not closure_ids.is_file()
        ):
            raise BuildingScopeError(
                "building_relation_incomplete",
                "building closure identity is invalid",
            )
        if required_count:
            self._rehydrate_building_closure(
                source_pbf,
                clipped_pbf,
                closure_ids,
                source_snapshot_sha256,
                job_dir,
                closure_plan=closure_plan,
                source_index_manifest=source_index_manifest,
                cancellation_check=cancellation_check,
            )
        self._run_preprocessing_command(
            [
                sys.executable,
                str(scripts_root / "build_building_calibration.py"),
                "--source-pbf", str(source_pbf),
                "--source-sha256", source_snapshot_sha256,
                "--rules",
                str(self.paths.osm_extract_root / "conf" / "building_height_rules.yaml"),
                "--scope-plan", str(scope_plan_path),
                "--closure-plan", str(closure_plan),
                "--cache-root", str(cache_root),
                "--result-json", str(calibration_result),
                "--full-precompute",
                *self._source_preparation_flags(source_snapshot_sha256),
            ],
            cwd=scripts_root,
            policy=BUILDING_CALIBRATION_COMMAND_POLICY,
            on_phase_progress=on_phase_progress,
            default_unit="calibration_cells",
            total_blocks=total_blocks,
            timings=preprocessing_timings,
            cancellation_check=cancellation_check,
        )
        try:
            calibration = json.loads(calibration_result.read_bytes())
            calibration_manifest = Path(calibration.pop("manifestPath"))
            calibration_generation = calibration_generation_from_manifest(
                calibration_manifest,
                source_snapshot_sha256=source_snapshot_sha256,
                calibration_key=calibration.get("calibrationKey"),
            )
        except (OSError, TypeError, ValueError, KeyError) as exc:
            raise BuildingScopeError(
                "building_calibration_unavailable",
                "building calibration did not publish valid result metadata",
            ) from exc
        if (
            source_index.get("sourceSnapshotSha256") != source_snapshot_sha256
            or calibration.get("sourceSnapshotSha256") != source_snapshot_sha256
            or not source_index_manifest.is_file()
            or not calibration_manifest.is_file()
            or calibration_generation != expected_calibration_generation
        ):
            raise BuildingScopeError(
                "building_calibration_unavailable",
                "building calibration result identity is invalid",
            )
        execution = dict(calibration)
        scope_document.pop("scopePlanSha256", None)
        requested_cells = {
            tuple(cell) for cell in scope_document["calibration"]["sampleCells"]
        }
        requested_cells.update(
            tuple(cell) for cell in closure.get("calibrationSampleCells", [])
        )
        calibration = {
            "sourceSnapshotSha256": source_snapshot_sha256,
            "rulesSha256": execution["rulesSha256"],
            **calibration_generation,
            "cellsRequested": len(requested_cells),
            "cellsHits": len(requested_cells),
            "cellsMisses": 0,
            "cellsRebuilt": 0,
        }
        return calibration_manifest, source_index_manifest, {
            "sourceBytes": source_pbf.stat().st_size,
            "sourceIndex": source_index,
            "closure": {
                "closurePlanSha256": closure["closurePlanSha256"],
                "candidateCount": len(closure["candidateKeys"]),
                "relationCount": len(closure["requiredRelationKeys"]),
                "wayCount": len(closure["requiredWayKeys"]),
                "nodeCount": len(closure["requiredNodeKeys"]),
                "calibrationCellCount": len(closure["calibrationSampleCells"]),
            },
            "calibration": calibration,
            "calibrationExecution": execution,
            "phaseTimings": {
                key: round(value, 6)
                for key, value in preprocessing_timings.items()
            },
        }

    def _selected_dependency_metrics(
        self,
        source_pbf: Path,
        source_snapshot_sha256: str,
        scope_plan: ScopePlan,
        calibration_generation: dict[str, Any],
        *,
        temporary_parent: Path,
        on_phase_progress=None,
        cancellation_check=None,
    ) -> dict[str, Any]:
        temporary_parent.mkdir(parents=True, exist_ok=True)
        scripts_root = self.paths.osm_extract_root / "scripts"
        with tempfile.TemporaryDirectory(
            prefix="building-dependency-metadata-",
            dir=temporary_parent,
        ) as temporary:
            root = Path(temporary)
            scope_path = root / "scope-plan.json"
            source_index_result = root / "source-index-result.json"
            closure_plan = root / "building-closure-plan.json"
            closure_ids = root / "building-closure-ids.txt"
            scope_plan.write(scope_path)
            self._restore_prepared_source_index(source_snapshot_sha256)
            self._run_preprocessing_command(
                [
                    sys.executable,
                    str(scripts_root / "build_building_source_index.py"),
                    "--source-pbf",
                    str(source_pbf),
                    "--source-sha256",
                    source_snapshot_sha256,
                    "--cache-root",
                    str(self.paths.building_cache_root),
                    "--result-json",
                    str(source_index_result),
                    *self._source_preparation_flags(source_snapshot_sha256),
                ],
                cwd=scripts_root,
                policy=SOURCE_INDEX_COMMAND_POLICY,
                on_phase_progress=on_phase_progress,
                default_unit="source_index",
                total_blocks=len(scope_plan.output_blocks),
                cancellation_check=cancellation_check,
            )
            try:
                source_index = json.loads(source_index_result.read_bytes())
                source_index_manifest = Path(source_index.pop("manifestPath"))
            except (OSError, TypeError, ValueError, KeyError) as exc:
                raise SubsetReuseUnavailable(
                    "building source index metadata is unavailable"
                ) from exc
            self._run_preprocessing_command(
                [
                    sys.executable,
                    str(scripts_root / "build_building_closure.py"),
                    "--source-index-manifest",
                    str(source_index_manifest),
                    "--scope-plan",
                    str(scope_path),
                    "--closure-plan",
                    str(closure_plan),
                    "--ids-output",
                    str(closure_ids),
                ],
                cwd=scripts_root,
                policy=BUILDING_PREPROCESSING_COMMAND_POLICY,
                on_phase_progress=on_phase_progress,
                default_unit="relation_closure",
                total_blocks=len(scope_plan.output_blocks),
                cancellation_check=cancellation_check,
            )
            try:
                closure = json.loads(closure_plan.read_bytes())
            except (OSError, TypeError, ValueError) as exc:
                raise SubsetReuseUnavailable(
                    "building closure metadata is unavailable"
                ) from exc
        calibration_identity = selected_calibration_identity(
            source_snapshot_sha256=source_snapshot_sha256,
            rules_path=(
                self.paths.osm_extract_root / "conf" / "building_height_rules.yaml"
            ),
            scope_plan=scope_plan,
        )
        requested_cells = set(scope_plan.calibration_sample_cells)
        requested_cells.update(
            tuple(cell) for cell in closure.get("calibrationSampleCells", [])
        )
        return {
            "sourceIndex": source_index,
            "closure": {
                "closurePlanSha256": closure["closurePlanSha256"],
                "candidateCount": len(closure["candidateKeys"]),
                "relationCount": len(closure["requiredRelationKeys"]),
                "wayCount": len(closure["requiredWayKeys"]),
                "nodeCount": len(closure["requiredNodeKeys"]),
                "calibrationCellCount": len(closure["calibrationSampleCells"]),
            },
            "calibration": {
                "sourceSnapshotSha256": source_snapshot_sha256,
                "rulesSha256": calibration_identity["rulesSha256"],
                **calibration_generation,
                "cellsRequested": len(requested_cells),
                "cellsHits": len(requested_cells),
                "cellsMisses": 0,
                "cellsRebuilt": 0,
            },
        }

    def _rehydrate_building_closure(
        self,
        source_pbf: Path,
        clipped_pbf: Path,
        closure_ids: Path,
        source_snapshot_sha256: str,
        job_dir: Path,
        *,
        closure_plan: Path | None = None,
        source_index_manifest: Path | None = None,
        cancellation_check=None,
    ) -> None:
        prepared = self._prepared_source_required(source_snapshot_sha256)
        if not prepared and sha256_file(source_pbf) != source_snapshot_sha256:
            raise BuildingScopeError(
                "building_source_snapshot_changed",
                "source snapshot changed before building closure rehydration",
            )
        closure_pbf = job_dir / "building-closure.osm.pbf"
        merged_pbf = job_dir / "clipped-with-building-closure.osm.pbf"
        if prepared:
            if closure_plan is None or source_index_manifest is None:
                raise BuildingScopeError(
                    "building_relation_incomplete", "prepared closure metadata is unavailable",
                )
            closure_xml = job_dir / "building-closure.osm"
            self._run_command(
                [
                    sys.executable,
                    str(self.paths.osm_extract_root / "scripts" / "export_building_closure.py"),
                    "--source-index-manifest", str(source_index_manifest),
                    "--closure-plan", str(closure_plan),
                    "--clipped-pbf", str(clipped_pbf),
                    "--output-xml", str(closure_xml),
                ],
                policy=GENERIC_EXTRACTION_COMMAND_POLICY,
                cancellation_check=cancellation_check,
            )
            self._run_command(
                ["osmium", "cat", str(closure_xml), "-o", str(closure_pbf), "--overwrite"],
                policy=GENERIC_EXTRACTION_COMMAND_POLICY,
                cancellation_check=cancellation_check,
            )
        else:
            # The ID list already names every relation, way and node of the
            # closure. --add-referenced would also ask for members the source
            # itself lacks, and getid fails on any object it cannot find.
            self._run_command(
                [
                    "osmium", "getid", str(source_pbf),
                    "--id-file", str(closure_ids), "-o", str(closure_pbf), "--overwrite",
                ],
                policy=GENERIC_EXTRACTION_COMMAND_POLICY,
                cancellation_check=cancellation_check,
            )
        self._run_command(
            [
                "osmium", "merge", str(clipped_pbf), str(closure_pbf),
                "-o", str(merged_pbf), "--overwrite",
            ],
            policy=GENERIC_EXTRACTION_COMMAND_POLICY,
            cancellation_check=cancellation_check,
        )
        if not prepared and sha256_file(source_pbf) != source_snapshot_sha256:
            merged_pbf.unlink(missing_ok=True)
            raise BuildingScopeError(
                "building_source_snapshot_changed",
                "source snapshot changed during building closure rehydration",
            )
        os.replace(merged_pbf, clipped_pbf)

    def _convert_to_geojson(
        self,
        job: MapJob,
        clipped_pbf: Path,
        geojson_prefix: Path,
        *,
        bounds=None,
        source_index_manifest: Path | None = None,
        scope_plan_path: Path | None = None,
        building_closure_plan_path: Path | None = None,
        relation_retry_count: int = 0,
        parse_building_failures: bool = False,
        cancellation_check=None,
    ) -> None:
        bounds = bounds or job.geometry.bounds
        script = self.paths.osm_extract_root / "scripts" / "pbf_to_geojson.sh"
        args = [
                "bash",
                str(script),
                str(bounds.min_lon),
                str(bounds.min_lat),
                str(bounds.max_lon),
                str(bounds.max_lat),
                str(clipped_pbf),
                str(geojson_prefix),
                "--renderer-format",
                str(renderer_format_version(job.request)),
            ]
        if source_index_manifest is not None:
            if scope_plan_path is None:
                raise ValueError("source index audit requires a scope plan")
            if building_closure_plan_path is not None and not building_closure_plan_path.is_file():
                raise ValueError("building closure plan is unavailable")
            if relation_retry_count < 0:
                raise ValueError("relation retry count cannot be negative")
            args.extend(
                [
                    str(source_index_manifest),
                    str(scope_plan_path),
                    str(relation_retry_count),
                ]
            )
            if building_closure_plan_path is not None:
                args.append(str(building_closure_plan_path))
        try:
            self._run_command(
                args,
                policy=CONVERSION_COMMAND_POLICY,
                cwd=self.paths.osm_extract_root / "scripts",
                cancellation_check=cancellation_check,
            )
        except subprocess.CalledProcessError as exc:
            if not parse_building_failures:
                raise
            output = "\n".join(
                value
                for value in (
                    getattr(exc, "stdout", None),
                    getattr(exc, "stderr", None),
                    getattr(exc, "output", None),
                )
                if isinstance(value, str)
            )
            failure = parse_building_failure(output)
            if failure is not None:
                raise BuildingScopeError(
                    failure["code"],
                    failure["message"],
                    diagnostic=failure.get("diagnostic"),
                ) from exc
            raise

    def _allow_dense_buildings(self, job: MapJob) -> bool:
        return (
            self.deployment_channel == "development"
            and renderer_format_version(job.request) == BUILDING_RENDERER_FORMAT_VERSION
        )

    def _building_pages_enabled(self, job: MapJob) -> bool:
        """Whether this job may store crowded blocks as FMD1 building pages.

        Pages need readers that report the building-pages feature, which
        firmware enables only in development-trust profiles until each
        board's physical gate passes, so production jobs keep the standard
        tiers and fail typed when a block exceeds them.
        """
        return self.deployment_channel == "development" and renderer_has_buildings(
            renderer_format_version(job.request)
        )

    def _extract_features(
        self,
        job: MapJob,
        geojson_prefix: Path,
        raw_output_dir: Path,
        *,
        bounds=None,
        on_progress=None,
        scope_plan_path: Path | None = None,
        source_index_manifest: Path | None = None,
        calibration_manifest: Path | None = None,
        calibration_source_sha256: str | None = None,
        building_block_cache_identity_path: Path | None = None,
        building_cache_only: bool = False,
        on_phase_progress=None,
        planned_scope_marker: dict[str, Any] | None = None,
        cancellation_check=None,
    ) -> dict[str, Any]:
        bounds = bounds or job.geometry.bounds
        script = self.paths.osm_extract_root / "scripts" / "extract_features.py"
        args = [
            sys.executable,
            str(script),
            str(bounds.min_lon),
            str(bounds.min_lat),
            str(bounds.max_lon),
            str(bounds.max_lat),
            str(geojson_prefix),
            str(raw_output_dir),
        ]
        format_version = renderer_format_version(job.request)
        args.extend(
            ["--renderer-format", str(vector_renderer_format_version(format_version))]
        )
        if renderer_has_labels(format_version):
            labels = job.request["labels"]
            for language in labels["preferredLanguages"]:
                args.extend(["--preferred-language", language])
            args.extend(
                ["--international-fallback", labels["internationalFallback"]]
            )
        if self._allow_dense_buildings(job):
            args.append("--allow-dense-building-blocks")
        if self._building_pages_enabled(job):
            args.append("--building-pages")
        if scope_plan_path is not None:
            args.extend(["--scope-plan", str(scope_plan_path)])
            if planned_scope_marker is not None:
                args.append("--suppress-scope-marker")
            if source_index_manifest is not None:
                args.extend(["--source-index-manifest", str(source_index_manifest)])
        if calibration_manifest is not None:
            args.extend(["--calibration-manifest", str(calibration_manifest)])
            args.extend(
                ["--calibration-source-sha256", str(calibration_source_sha256)]
            )
        if building_block_cache_identity_path is not None:
            args.extend(
                [
                    "--building-block-cache-root",
                    str(self.paths.building_cache_root),
                    "--building-block-cache-identity",
                    str(building_block_cache_identity_path),
                    "--building-block-workers",
                    str(self.building_block_workers),
                ]
            )
            if building_cache_only:
                args.append("--building-cache-only")
        elif building_cache_only:
            raise ValueError(
                "cache-only building assembly requires a block cache identity"
            )
        if (
            renderer_has_buildings(format_version)
            and job.geometry.geometry is not None
            and job.geometry.mode.value in {"custom_polygon", "route_corridor"}
        ):
            selection_path = geojson_prefix.parent / "feature-selection.geojson"
            selection_path.write_text(
                json.dumps(
                    job.geometry.geometry,
                    sort_keys=True,
                    separators=(",", ":"),
                ),
                encoding="utf-8",
            )
            args.extend(["--selection-geometry", str(selection_path)])
            if job.geometry.mode.value == "route_corridor":
                args.extend(
                    ["--selection-buffer-m", str(job.geometry.corridor_width_m)]
                )
        if renderer_includes_pois(format_version):
            # The signed Nearby coverage is the complete target-5 output set.
            # Selection masks, calibration and closure inputs are unchanged;
            # features crossing the selection edge cannot emit extra blocks.
            output_blocks_path = geojson_prefix.parent / "nearby-output-blocks.json"
            output_blocks_path.write_text(
                json.dumps(
                    {
                        "schemaVersion": 1,
                        "blockSizeMeters": MAP_BLOCK_SIZE_METERS,
                        "blocks": [
                            [block.x, block.y] for block in nearby_output_blocks(job)
                        ],
                    },
                    sort_keys=True,
                    separators=(",", ":"),
                ),
                encoding="utf-8",
            )
            args.extend(["--output-blocks", str(output_blocks_path)])
        progress_coalescer = ProgressCoalescer()
        label_stats: dict[str, Any] | None = None
        building_stats: dict[str, Any] | None = None
        poi_stats: dict[str, Any] | None = None
        building_scope: dict[str, Any] | None = None
        building_complexity: dict[str, int] | None = None
        building_block_cache_evidence: dict[str, Any] | None = None
        tile_feature_budget: dict[str, Any] | None = None

        def handle_output(line: str) -> None:
            nonlocal label_stats, building_stats, poi_stats, building_scope, building_complexity, building_block_cache_evidence
            nonlocal tile_feature_budget
            geometry = _parse_structured_stats(line, "GEOMETRY_DIAGNOSTICS:")
            if geometry is not None and isinstance(geometry.get("tileFeatureBudget"), dict):
                tile_feature_budget = geometry["tileFeatureBudget"]
            preprocess_progress = parse_building_preprocess_progress(line)
            if preprocess_progress is not None:
                self._emit_phase_progress(
                    on_phase_progress,
                    phase="building_preprocessing",
                    unit=preprocess_progress["unit"],
                    completed=preprocess_progress["completed"],
                    total=preprocess_progress["total"],
                    total_blocks=(
                        planned_scope_marker.get("outputBlockCount")
                        if isinstance(planned_scope_marker, dict)
                        else None
                    ),
                    indeterminate=preprocess_progress["indeterminate"],
                )
            parsed_block_cache = parse_building_block_cache(line)
            if parsed_block_cache is not None:
                if building_block_cache_evidence is not None:
                    raise RuntimeError(
                        "building-aware extraction emitted BUILDING_BLOCK_CACHE more than once"
                    )
                building_block_cache_evidence = parsed_block_cache
                self._emit_phase_progress(
                    on_phase_progress,
                    phase="building_preprocessing",
                    unit="building_cache_lookup",
                    completed=parsed_block_cache["requestedBlockCount"],
                    total=parsed_block_cache["requestedBlockCount"],
                    total_blocks=parsed_block_cache["requestedBlockCount"],
                    indeterminate=False,
                    estimator_evidence={
                        "buildingBlockCache": parsed_block_cache
                    },
                )
            progress = parse_map_progress(line)
            if progress is not None and progress_coalescer.should_emit(*progress):
                self._emit_phase_progress(
                    on_phase_progress,
                    phase="block_encoding",
                    unit="blocks",
                    completed=progress[0],
                    total=progress[1],
                    total_blocks=progress[1],
                    indeterminate=False,
                )
                if on_progress:
                    on_progress(*progress)
            parsed_label_stats = parse_label_stats(line)
            if parsed_label_stats is not None:
                label_stats = parsed_label_stats
            parsed_building_stats = parse_building_stats(line)
            if parsed_building_stats is not None:
                building_stats = parsed_building_stats
            parsed_poi_stats = parse_poi_stats(line)
            if parsed_poi_stats is not None:
                poi_stats = parsed_poi_stats
            parsed_building_complexity = parse_building_complexity(line)
            if parsed_building_complexity is not None:
                if building_complexity is None:
                    building_complexity = parsed_building_complexity
                    self._emit_phase_progress(
                        on_phase_progress,
                        phase="building_preprocessing",
                        unit="building_complexity",
                        completed=1,
                        total=1,
                        total_blocks=(
                            planned_scope_marker.get("outputBlockCount")
                            if isinstance(planned_scope_marker, dict)
                            else None
                        ),
                        indeterminate=False,
                        estimator_evidence={
                            "complexity": parsed_building_complexity
                        },
                    )
            parsed_building_scope = parse_building_scope(line)
            if parsed_building_scope is not None:
                if building_scope is not None:
                    raise RuntimeError("building-aware extraction emitted BUILDING_SCOPE more than once")
                building_scope = parsed_building_scope

        try:
            if (
                on_progress or on_phase_progress or cancellation_check is not None
            ) and hasattr(self.runner, "run_streaming"):
                streaming_kwargs = {
                    "cwd": self.paths.osm_extract_root / "scripts",
                    "on_output": handle_output,
                }
                if isinstance(self.runner, CommandRunner):
                    streaming_kwargs["policy"] = PACKAGING_COMMAND_POLICY
                if cancellation_check is not None:
                    streaming_kwargs["cancellation_check"] = cancellation_check
                self.runner.run_streaming(args, **streaming_kwargs)
            else:
                run_kwargs = {
                    "cwd": self.paths.osm_extract_root / "scripts"
                }
                if isinstance(self.runner, CommandRunner):
                    run_kwargs["policy"] = PACKAGING_COMMAND_POLICY
                output = self.runner.run(args, **run_kwargs)
                for line in output.splitlines():
                    handle_output(line)
        except subprocess.CalledProcessError as exc:
            output = "\n".join(
                value
                for value in (
                    getattr(exc, "stdout", None),
                    getattr(exc, "stderr", None),
                    getattr(exc, "output", None),
                )
                if isinstance(value, str)
            )
            failure = parse_building_failure(output)
            if failure is not None:
                raise BuildingScopeError(
                    failure["code"],
                    failure["message"],
                    diagnostic=failure.get("diagnostic"),
                ) from exc
            raise
        metrics = self._build_metrics(
            format_version,
            label_stats,
            building_stats,
            poi_stats,
            planned_scope_marker or building_scope,
            building_complexity,
            require_building_scope=(
                scope_plan_path is not None and planned_scope_marker is None
            ),
        )
        if tile_feature_budget is not None:
            metrics["tileFeatureBudget"] = tile_feature_budget
        return metrics

    @staticmethod
    def _build_metrics(
        format_version: int,
        stats: dict[str, Any] | None,
        building_stats: dict[str, Any] | None,
        poi_stats: dict[str, Any] | None = None,
        building_scope: dict[str, Any] | None = None,
        building_complexity: dict[str, int] | None = None,
        *,
        require_building_scope: bool = False,
    ) -> dict[str, Any]:
        if not renderer_has_labels(format_version):
            return {}
        if stats is None:
            raise RuntimeError("label-aware extraction did not emit LABEL_STATS")
        phase_timings = stats.pop("phaseTimings", {})
        if not isinstance(phase_timings, dict) or not all(
            isinstance(key, str)
            and isinstance(value, (int, float))
            and not isinstance(value, bool)
            and math.isfinite(float(value))
            and value >= 0
            for key, value in phase_timings.items()
        ):
            raise RuntimeError("label-aware extraction emitted invalid phase timings")
        result = {
            "labelBuild": stats,
            "labelPhaseTimings": phase_timings,
        }
        if renderer_has_buildings(format_version):
            if building_stats is None:
                raise RuntimeError("building-aware extraction did not emit BUILDING_STATS")
            building_phase_timings = building_stats.pop("phaseTimings", {})
            if not isinstance(building_phase_timings, dict) or not all(
                isinstance(key, str)
                and isinstance(value, (int, float))
                and not isinstance(value, bool)
                and math.isfinite(float(value))
                and value >= 0
                for key, value in building_phase_timings.items()
            ):
                raise RuntimeError(
                    "building-aware extraction emitted invalid phase timings"
                )
            result["buildingBuild"] = building_stats
            if building_complexity is not None:
                result["buildingComplexity"] = building_complexity
            result["buildingScriptPhaseTimings"] = building_phase_timings
            if require_building_scope and building_scope is None:
                raise RuntimeError("selected building extraction did not emit BUILDING_SCOPE")
            if building_scope is not None:
                result["buildingScope"] = building_scope
        if renderer_includes_pois(format_version):
            if poi_stats is None:
                raise RuntimeError("POI-aware extraction did not emit POI_STATS")
            poi_phase_timings = poi_stats.pop("phaseTimings", {})
            if not isinstance(poi_phase_timings, dict) or not all(
                isinstance(key, str)
                and isinstance(value, (int, float))
                and not isinstance(value, bool)
                and math.isfinite(float(value))
                and value >= 0
                for key, value in poi_phase_timings.items()
            ):
                raise RuntimeError("POI-aware extraction emitted invalid phase timings")
            result["poiBuild"] = poi_stats
            result["poiPhaseTimings"] = poi_phase_timings
        return result

    def _stage_subset_pack(
        self,
        child: MapJob,
        parent: MapJob,
        pack_root: Path,
    ) -> dict[str, Any]:
        if not parent.pack_path or not parent.map_id:
            raise SubsetReuseUnavailable("parent map pack is unavailable")
        parent_archive = Path(parent.pack_path)
        if not parent_archive.is_file():
            raise SubsetReuseUnavailable("parent map pack is missing")
        parent_zip_artifact = next(
            (
                artifact
                for artifact in parent.artifacts
                if artifact.format == ZIP_STORED_FORMAT
            ),
            None,
        )
        if parent_zip_artifact is None:
            raise SubsetReuseUnavailable("parent map pack has no immutable ZIP identity")
        try:
            parent_identity_matches = (
                parent_archive.stat().st_size == parent_zip_artifact.bytes
                and sha256_file(parent_archive) == parent_zip_artifact.sha256
            )
        except OSError as exc:
            raise SubsetReuseUnavailable("parent map pack cannot be read") from exc
        if not parent_identity_matches:
            raise SubsetReuseUnavailable("parent map pack identity is invalid")
        if renderer_includes_pois(renderer_format_version(child.request)):
            try:
                required = set(nearby_output_blocks(child))
            except BuildingScopeError as exc:
                raise SubsetReuseUnavailable(str(exc)) from exc
        elif (
            self.building_scope_mode == "selected"
            and renderer_format_version(child.request)
            == BUILDING_RENDERER_FORMAT_VERSION
        ):
            calibration = load_building_calibration_window(
                self.paths.osm_extract_root / "conf" / "building_height_rules.yaml"
            )
            required = set(
                self._plan_selected_scope(child, calibration).output_blocks
            )
        else:
            required = required_blocks(child.geometry.bounds)
        child_map_id = child.map_id or stable_map_id(child)
        copied_fmb_blocks = set()
        copied_paths: set[str] = set()

        try:
            with zipfile.ZipFile(parent_archive, "r") as archive:
                infos = archive.infolist()
                names = [info.filename for info in infos]
                if len(names) != len(set(names)):
                    raise SubsetReuseUnavailable("parent map pack has duplicate entries")
                try:
                    manifest_info = archive.getinfo("manifest.json")
                except KeyError as exc:
                    raise SubsetReuseUnavailable("parent map manifest is missing") from exc
                if manifest_info.file_size > 16 * 1024 * 1024:
                    raise SubsetReuseUnavailable("parent map manifest is too large")
                manifest = json.loads(archive.read(manifest_info))
                if not isinstance(manifest, dict) or manifest.get("mapId") != parent.map_id:
                    raise SubsetReuseUnavailable("parent map manifest identity is invalid")
                if manifest.get("bounds") != parent.geometry.bounds.to_list():
                    raise SubsetReuseUnavailable("parent map manifest bounds are invalid")
                preview = manifest.get("preview")
                if (
                    not isinstance(preview, dict)
                    or preview.get("path") != "preview.png"
                    or isinstance(preview.get("bytes"), bool)
                    or not isinstance(preview.get("bytes"), int)
                    or preview["bytes"] <= 0
                    or not isinstance(preview.get("sha256"), str)
                    or not re.fullmatch(r"[0-9a-f]{64}", preview["sha256"])
                ):
                    raise SubsetReuseUnavailable("parent map preview identity is invalid")
                try:
                    preview_info = archive.getinfo(preview["path"])
                except KeyError as exc:
                    raise SubsetReuseUnavailable("parent map preview is missing") from exc
                preview_bytes = archive.read(preview_info)
                if (
                    preview_info.is_dir()
                    or preview_info.flag_bits & 0x1
                    or preview_info.compress_type != zipfile.ZIP_STORED
                    or preview_info.file_size != preview["bytes"]
                    or hashlib.sha256(preview_bytes).hexdigest() != preview["sha256"]
                ):
                    raise SubsetReuseUnavailable("parent map preview hash is invalid")
                files = manifest.get("files")
                if not isinstance(files, list) or not files:
                    raise SubsetReuseUnavailable("parent map manifest has no files")

                manifest_paths: set[str] = set()
                copied_font_asset = False
                for entry in files:
                    if not isinstance(entry, dict):
                        raise SubsetReuseUnavailable("parent map manifest file is invalid")
                    path = entry.get("path")
                    byte_count = entry.get("bytes")
                    expected_sha256 = entry.get("sha256")
                    if (
                        not isinstance(path, str)
                        or isinstance(byte_count, bool)
                        or not isinstance(byte_count, int)
                        or byte_count < 0
                        or not isinstance(expected_sha256, str)
                        or not re.fullmatch(r"[0-9a-f]{64}", expected_sha256)
                    ):
                        raise SubsetReuseUnavailable("parent map manifest file is invalid")
                    try:
                        validate_pack_path(path)
                    except ValueError as exc:
                        raise SubsetReuseUnavailable(str(exc)) from exc
                    if path in manifest_paths:
                        raise SubsetReuseUnavailable("parent map manifest has duplicate files")
                    manifest_paths.add(path)
                    parts = path.split("/")
                    if len(parts) != 4 or parts[1] != parent.map_id:
                        raise SubsetReuseUnavailable("parent map file identity is invalid")
                    block = block_from_pack_path(path)
                    is_font_asset = parts[2:] == ["assets", "street-labels.fma"]
                    if block not in required and not is_font_asset:
                        continue
                    try:
                        info = archive.getinfo(path)
                    except KeyError as exc:
                        raise SubsetReuseUnavailable("parent map file is missing") from exc
                    if (
                        info.is_dir()
                        or info.flag_bits & 0x1
                        or info.compress_type != zipfile.ZIP_STORED
                        or info.file_size != byte_count
                    ):
                        raise SubsetReuseUnavailable("parent map file metadata is invalid")
                    extension = Path(path).suffix.removeprefix(".")
                    destination_relative = (
                        f"VECTMAP/{child_map_id}/assets/street-labels.fma"
                        if is_font_asset
                        else child_pack_path(child_map_id, block, extension)
                    )
                    if destination_relative in copied_paths:
                        raise SubsetReuseUnavailable("parent block selection is ambiguous")
                    copied_paths.add(destination_relative)
                    destination = pack_root / destination_relative
                    destination.parent.mkdir(parents=True, exist_ok=True)
                    digest = hashlib.sha256()
                    copied = 0
                    with archive.open(info, "r") as source, destination.open("xb") as output:
                        for chunk in iter(lambda: source.read(1024 * 1024), b""):
                            output.write(chunk)
                            digest.update(chunk)
                            copied += len(chunk)
                    if copied != byte_count or digest.hexdigest() != expected_sha256:
                        destination.unlink(missing_ok=True)
                        raise SubsetReuseUnavailable("parent map block hash is invalid")
                    if extension == "fmb":
                        copied_fmb_blocks.add(block)
                    if is_font_asset:
                        copied_font_asset = True
        except SubsetReuseUnavailable:
            raise
        except (OSError, ValueError, zipfile.BadZipFile, json.JSONDecodeError) as exc:
            raise SubsetReuseUnavailable(f"parent map pack is invalid: {exc}") from exc

        self._validate_reuse_artifact_records(parent, manifest, preview_bytes)
        if copied_fmb_blocks != required:
            raise SubsetReuseUnavailable(
                "parent map does not contain every required binary block"
            )
        if renderer_has_labels(renderer_format_version(child.request)) and not copied_font_asset:
            raise SubsetReuseUnavailable("parent label-aware map has no label font asset")
        return manifest

    def _validate_reuse_artifact_records(
        self,
        candidate: MapJob,
        manifest: dict[str, Any],
        preview_bytes: bytes,
    ) -> None:
        formats = [artifact.format for artifact in candidate.artifacts]
        object_keys = [artifact.object_key for artifact in candidate.artifacts]
        if (
            len(formats) != len(set(formats))
            or len(object_keys) != len(set(object_keys))
            or formats.count(ZIP_STORED_FORMAT) != 1
            or any(
                value not in {ZIP_STORED_FORMAT, BIKE_MAP_STREAM_FORMAT}
                for value in formats
            )
        ):
            raise SubsetReuseUnavailable("parent artifact set is ambiguous")
        stream = next(
            (
                artifact
                for artifact in candidate.artifacts
                if artifact.format == BIKE_MAP_STREAM_FORMAT
            ),
            None,
        )
        if stream is None:
            return
        if (
            stream.filename != f"{candidate.map_id}.bmap"
            or stream.media_type != BIKE_MAP_STREAM_MEDIA_TYPE
            or (
                stream.producer_build_sha256 is not None
                and stream.producer_build_sha256 != self.producer_build_sha256
            )
            or (
                stream.producer_image_digest is not None
                and stream.producer_image_digest != self.producer_image_digest
            )
        ):
            raise SubsetReuseUnavailable("parent map stream identity is invalid")
        stream_manifest = json.loads(json.dumps(manifest))
        stream_manifest["preview"]["dataBase64"] = base64.b64encode(
            preview_bytes
        ).decode("ascii")
        stream_manifest["producer"] = {
            "buildSha256": self.producer_build_sha256,
            "imageDigest": self.producer_image_digest,
        }
        expected_manifest_bytes = canonical_stream_manifest_bytes(stream_manifest)
        expected_receipt = manifest_receipt(expected_manifest_bytes)
        if stream.manifest_receipt != expected_receipt:
            raise SubsetReuseUnavailable(
                "parent map stream does not match the ZIP manifest"
            )
        if self.artifact_store is None or not hasattr(
            self.artifact_store, "read_prefix"
        ):
            raise SubsetReuseUnavailable("parent map stream cannot be inspected")
        maximum_prefix = (
            FIXED_HEADER_BYTES
            + MAX_MANIFEST_BYTES
            + 4
            + MAX_KEY_ID_BYTES
            + RAW_P256_SIGNATURE_BYTES
        )
        prefix = self.artifact_store.read_prefix(
            stream.object_key,
            maximum_bytes=maximum_prefix,
        )
        try:
            if not isinstance(prefix, bytes) or len(prefix) < FIXED_HEADER_BYTES:
                raise ValueError("stream prefix is missing")
            header = MapStreamHeader.decode(prefix[:FIXED_HEADER_BYTES])
            signed_prefix_bytes = (
                FIXED_HEADER_BYTES
                + header.manifest_bytes
                + header.signature_envelope_bytes
            )
            if len(prefix) < signed_prefix_bytes or header.total_bytes != stream.bytes:
                raise ValueError("stream prefix length is invalid")
            actual_manifest = prefix[
                FIXED_HEADER_BYTES : FIXED_HEADER_BYTES + header.manifest_bytes
            ]
            envelope_bytes = prefix[
                FIXED_HEADER_BYTES + header.manifest_bytes : signed_prefix_bytes
            ]
            envelope = MapStreamSignatureEnvelope.decode(envelope_bytes)
            if (
                actual_manifest != expected_manifest_bytes
                or manifest_receipt(actual_manifest) != stream.manifest_receipt
                or signed_manifest_receipt(actual_manifest, envelope_bytes)
                != stream.signed_manifest_receipt
                or envelope.key_id != stream.signature_key_id
                or header.file_count != len(json.loads(actual_manifest)["files"])
                or header.payload_bytes
                != sum(entry["bytes"] for entry in json.loads(actual_manifest)["files"])
            ):
                raise ValueError("stream identity does not match")
        except (KeyError, TypeError, ValueError, json.JSONDecodeError) as exc:
            raise SubsetReuseUnavailable(
                "parent map stream bytes do not match the ZIP manifest"
            ) from exc

    def _stage_vectmap(self, raw_output_dir: Path, vectmap_output: Path) -> None:
        if not raw_output_dir.exists():
            raise FileNotFoundError(f"OSM_Extract output is missing: {raw_output_dir}")
        vectmap_output.mkdir(parents=True, exist_ok=True)
        for child in raw_output_dir.iterdir():
            destination = vectmap_output / child.name
            if child.is_dir():
                shutil.copytree(child, destination)
            elif child.suffix in {".fmb", ".fmp", ".fma"}:
                shutil.copy2(child, destination)

    def _pipeline_metadata(self) -> PipelineMetadata:
        return PipelineMetadata(
            osmium_version="producer-image-pinned",
            osm_extract_revision=self.producer_build_sha256 or "unknown",
            image_digest=self.producer_image_digest or "unknown",
        )


def run_job(
    store,
    pipeline: MapBuildPipeline,
    job_id: str,
    *,
    heartbeat_interval_seconds: float = 30.0,
    monitoring_store: MapMonitoringStore | None = None,
    estimate_coordinator=None,
) -> MapJob:
    queued_job = store.get(job_id)
    if (
        queued_job is not None
        and isinstance(pipeline, MapBuildPipeline)
        and pipeline.uses_chunked_preprocessing(queued_job)
    ):
        raise RuntimeError(
            "chunked map jobs require the normal MapWorker worker loop; "
            "the direct run_job development runner cannot schedule task quanta"
        )
    try:
        from .resource_report import worker_resource_report

        worker_capability = worker_resource_report().get("capability")
    except Exception:
        worker_capability = None
    worker_id = f"api-{uuid.uuid4().hex[:8]}"
    job = store.claim(job_id, worker_id)
    attempt_started_monotonic = time.monotonic()
    if estimate_coordinator is not None:
        estimate_coordinator.publish(
            job_id,
            worker_id=worker_id,
            phase=JobStatus.VALIDATING.value,
            force=True,
        )

    def record_monitoring(job: MapJob) -> None:
        if monitoring_store is None:
            return
        try:
            monitoring_store.record_job(job)
        except Exception:
            # Observability must never turn a completed map into a failed map.
            pass

    def reconcile_public_ready() -> None:
        if pipeline.building_task_store is None:
            return
        try:
            pipeline.building_task_store.reconcile_ready_plans((job_id,))
        except Exception:
            # The public artifact is already terminal. Maintenance retries and
            # reports this additive cross-store coordinator repair.
            pass

    def update(status: JobStatus) -> None:
        store.update_status_unless_cancelled(job_id, status, worker_id=worker_id)
        if estimate_coordinator is not None:
            estimate_coordinator.publish(
                job_id,
                worker_id=worker_id,
                phase=status.value,
                force=True,
            )

    def update_progress(completed: int, total: int) -> None:
        store.update_progress_unless_cancelled(job_id, completed, total, worker_id=worker_id)

    def update_phase_progress(progress: dict[str, Any]) -> None:
        observability = getattr(job, "_building_observability", None)
        if observability is None:
            observability = {
                "attemptStartedMonotonic": attempt_started_monotonic,
            }
            job._building_observability = observability
        if "firstProgressMilliseconds" not in observability:
            observability["firstProgressMilliseconds"] = max(
                0,
                int(round((time.monotonic() - attempt_started_monotonic) * 1_000)),
            )
        store.update_phase_progress_unless_cancelled(
            job_id,
            phase=progress["phase"],
            unit=progress["unit"],
            completed=progress.get("completed"),
            total=progress.get("total"),
            completed_blocks=progress.get("completedBlocks"),
            total_blocks=progress.get("totalBlocks"),
            indeterminate=progress["indeterminate"],
            worker_id=worker_id,
        )
        if estimate_coordinator is not None:
            raw_evidence = progress.get("estimatorEvidence")
            evidence = dict(raw_evidence) if isinstance(raw_evidence, dict) else {}
            evidence["progress"] = {
                key: progress[key]
                for key in ("phase", "unit", "completed", "total")
            }
            estimate_coordinator.publish(
                job_id,
                worker_id=worker_id,
                phase=progress["phase"],
                evidence=evidence,
                force=isinstance(raw_evidence, dict),
            )

    def cancellation_requested() -> bool:
        current = store.get(job_id)
        return current.status == JobStatus.CANCELLED or current.worker_id != worker_id

    try:
        with store.keep_worker_lease_alive(
            job_id,
            worker_id=worker_id,
            interval_seconds=heartbeat_interval_seconds,
        ):
            build_kwargs = {
                "on_status": update,
                "on_progress": update_progress,
            }
            if isinstance(pipeline, MapBuildPipeline):
                build_kwargs["on_phase_progress"] = update_phase_progress
                build_kwargs["cancellation_check"] = cancellation_requested
                build_kwargs["artifact_publication_lease"] = lambda object_key: (
                    store.artifact_publication_lease(
                        job_id,
                        object_key,
                        worker_id=worker_id,
                    )
                )
            if isinstance(pipeline, MapBuildPipeline):
                pipeline.prepare_combined_source(job, store, worker_id, cancellation_requested)
                selected_preprocessing = pipeline.uses_selected_preprocessing(job)
                if job.building_preprocessing_mode is not None:
                    store.freeze_building_preprocessing_mode_unless_cancelled(
                        job_id,
                        worker_id=worker_id,
                        building_preprocessing_mode=(
                            job.building_preprocessing_mode
                        ),
                    )
                if selected_preprocessing:
                    update(JobStatus.CONVERTING_FEATURES)
            reuse_identity = (
                pipeline.reuse_keys(
                    job,
                    on_phase_progress=update_phase_progress,
                    cancellation_check=cancellation_requested,
                )
                if isinstance(pipeline, MapBuildPipeline)
                else None
            )
            if job.building_preprocessing_inputs is not None:
                store.freeze_building_preprocessing_inputs_unless_cancelled(
                    job_id,
                    worker_id=worker_id,
                    building_preprocessing_inputs=(
                        job.building_preprocessing_inputs
                    ),
                    building_preprocessing_runtime=(
                        job.building_preprocessing_runtime
                    ),
                )
            reuse_strategy = None
            reuse_source_job_id = None
            if reuse_identity is not None:
                with pipeline.exact_reuse_identity_lease(
                    job,
                    on_phase_progress=update_phase_progress,
                    cancellation_check=cancellation_requested,
                ) as confirmed:
                    if confirmed is None:
                        raise RuntimeError(
                            "map build identity became unavailable under source lease"
                        )
                    reuse_identity = confirmed
                    reserved = store.set_build_keys_unless_cancelled(
                        job_id,
                        worker_id=worker_id,
                        build_cache_key=reuse_identity.exact,
                        build_compatibility_key=reuse_identity.compatibility,
                        building_preprocessing_inputs=(
                            job.building_preprocessing_inputs
                        ),
                    )
                    job.build_cache_key = reserved.build_cache_key
                    job.build_compatibility_key = reserved.build_compatibility_key
                    exact = store.find_exact_reuse_candidate(
                        job_id=job_id,
                        build_cache_key=reuse_identity.exact,
                    )
                    if exact is not None and pipeline.validate_exact_reuse_candidate(
                        job, exact
                    ):
                        if estimate_coordinator is not None:
                            estimate_coordinator.publish(
                                job_id,
                                worker_id=worker_id,
                                phase="reuse_exact",
                                outcome_class="exact_reuse",
                                force=True,
                            )
                        reused = store.complete_exact_reuse(
                            job_id,
                            worker_id=worker_id,
                            source_job_id=exact.job_id,
                            build_cache_key=reuse_identity.exact,
                            build_compatibility_key=reuse_identity.compatibility,
                            building_observability=deepcopy(
                                getattr(job, "_building_observability", {})
                            ),
                        )
                        if reused is not None:
                            reconcile_public_ready()
                            record_monitoring(reused)
                            return reused
                    build_result = None
                    if estimate_coordinator is not None:
                        estimate_coordinator.publish(
                            job_id,
                            worker_id=worker_id,
                            phase="reuse_resolved",
                            outcome_class="full_build",
                            force=True,
                        )
                    if (
                        not pipeline.uses_chunked_preprocessing(job)
                        and not request_has_contours(job.request)
                    ):
                        for parent in store.find_subset_reuse_candidates(
                            job,
                            build_compatibility_key=reuse_identity.compatibility,
                        ):
                            try:
                                build_result = pipeline.build_subset(
                                    job,
                                    parent,
                                    **build_kwargs,
                                )
                            except SubsetReuseUnavailable:
                                continue
                            reuse_strategy = "subset"
                            reuse_source_job_id = parent.job_id
                            if estimate_coordinator is not None:
                                estimate_coordinator.publish(
                                    job_id,
                                    worker_id=worker_id,
                                    phase="reuse_subset",
                                    outcome_class="subset_reuse",
                                    force=True,
                                )
                            break
                    if build_result is None:
                        if pipeline.uses_chunked_preprocessing(job):
                            build_result = pipeline.build_chunked(
                                job,
                                worker_id=worker_id,
                                worker_capability=worker_capability,
                                **build_kwargs,
                            )
                        else:
                            build_result = pipeline.build(job, **build_kwargs)
            else:
                if isinstance(pipeline, MapBuildPipeline) and pipeline.uses_chunked_preprocessing(job):
                    build_result = pipeline.build_chunked(
                        job,
                        worker_id=worker_id,
                        worker_capability=worker_capability,
                        **build_kwargs,
                    )
                else:
                    build_result = pipeline.build(job, **build_kwargs)
            map_id, archive_path = build_result
        published_archive = (
            pipeline.published_archive_path(map_id, job.job_id)
            if hasattr(pipeline, "published_archive_path")
            else archive_path
        )
        finished = store.complete_job(
            job_id,
            worker_id=worker_id,
            map_id=map_id,
            built_archive=archive_path,
            published_archive=published_archive,
            artifacts=getattr(build_result, "artifacts", None),
            artifact_metrics=getattr(build_result, "artifact_metrics", None),
            build_cache_key=(
                getattr(build_result, "build_cache_key", None)
                or (reuse_identity.exact if reuse_identity else None)
            ),
            build_cache_aliases=(
                getattr(build_result, "build_cache_aliases", None) or []
            ),
            build_identity_derivation=getattr(
                build_result, "build_identity_derivation", None
            ),
            build_compatibility_key=(
                getattr(build_result, "build_compatibility_key", None)
                or (reuse_identity.compatibility if reuse_identity else None)
            ),
            reuse_strategy=reuse_strategy,
            reuse_source_job_id=reuse_source_job_id,
        )
        reconcile_public_ready()
        record_monitoring(finished)
        return finished
    except BuildingChunkSchedulingYield:
        yielded = store.yield_chunked_job(job_id, worker_id=worker_id)
        record_monitoring(yielded)
        return yielded
    except Exception as exc:
        if isinstance(pipeline, MapBuildPipeline):
            try:
                pipeline.cleanup_failed_attempt(job)
            except OSError:
                pass
        current = store.get(job_id)
        if current.status == JobStatus.READY:
            # Never demote a published artifact because an additive action
            # after complete_job failed.
            record_monitoring(current)
            return current
        if current.status == JobStatus.CANCELLED or current.worker_id != worker_id:
            if (
                current.status == JobStatus.CANCELLED
                and isinstance(pipeline, MapBuildPipeline)
                and pipeline.artifact_store is not None
            ):
                store.queue_terminal_pending_artifacts(job_id)
                current = store.get(job_id)
            record_monitoring(current)
            return current
        error_message, error_code = safe_build_failure(job, exc)
        failed = store.update_status_unless_cancelled(
            job_id,
            JobStatus.FAILED,
            error=error_message,
            error_code=error_code,
            worker_id=worker_id,
        )
        if isinstance(pipeline, MapBuildPipeline) and pipeline.artifact_store is not None:
            store.queue_terminal_pending_artifacts(job_id)
            failed = store.get(job_id)
        record_monitoring(failed)
        return failed
