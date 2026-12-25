from __future__ import annotations

import fcntl
import hashlib
import json
import math
import os
import re
import threading
import uuid
from contextlib import contextmanager
from copy import deepcopy
from dataclasses import replace
from datetime import datetime, timezone
from functools import wraps
from pathlib import Path
from typing import Any, Iterable

from .admission import AdmissionCapacityError, QueueAdmissionPolicy, is_waiting
from .artifacts import ArtifactRecord
from .generation_profiles import GenerationProfilePolicy
from .geometry import GeometryError, normalize_geometry
from .limits import ACTIVE_STATUSES, JobLimits, LimitError
from .models import Bounds, GeometryMode, JobStatus, MapDownloadReceipt, MapJob, NormalizedGeometry, utc_now_iso
from .reuse import parent_contains_child_blocks
from .sources import SourceIndex, SourceResolutionError


class ArtifactGarbageCollectionError(RuntimeError):
    def __init__(self, *, removed: int, failures: list[tuple[str, Exception]]):
        self.removed = removed
        self.failed_object_keys = tuple(key for key, _ in failures)
        self.causes = tuple(exc for _, exc in failures)
        super().__init__(
            f"artifact garbage collection failed for {len(failures)} object(s) "
            f"after deleting {removed}"
        )


class JobRecordEnumerationError(RuntimeError):
    def __init__(self, failures: list[tuple[Path, Exception]]):
        self.failed_paths = tuple(path for path, _ in failures)
        self.causes = tuple(exc for _, exc in failures)
        super().__init__(
            f"failed to read {len(failures)} job record(s); "
            "destructive cleanup was skipped"
        )


class MapJobNotReadyForReceiptError(ValueError):
    """A new download receipt was sent for a job that is no longer ready.

    The job has ended (expired, failed or cancelled) or is still running, so
    no artifact can be downloaded from it. This is a conflict with the job's
    state, not a malformed request, and retrying it cannot succeed while the
    job stays in that state.
    """

    def __init__(self, status: str) -> None:
        super().__init__("map job is not ready")
        self.status = status


class UnsupportedRendererTargetError(ValueError):
    code = "unsupported_renderer_target"

    def __init__(
        self,
        requested_renderer_format_version: int,
        supported_renderer_format_versions: list[int],
    ):
        self.requested_renderer_format_version = requested_renderer_format_version
        self.supported_renderer_format_versions = tuple(
            supported_renderer_format_versions
        )
        super().__init__(
            f"renderer format {requested_renderer_format_version} generation "
            "is not available for this installation"
        )

    def response_detail(self) -> dict[str, Any]:
        return {
            "code": self.code,
            "message": str(self),
            "requestedRendererFormatVersion": self.requested_renderer_format_version,
            "supportedRendererFormatVersions": list(
                self.supported_renderer_format_versions
            ),
        }


class UnsupportedRendererFeaturesError(UnsupportedRendererTargetError):
    code = "unsupported_renderer_features"

    def __init__(self, supported: list[int], requested: tuple[str, ...], available: tuple[str, ...]):
        super().__init__(5, supported)
        self.requested_features = requested
        self.available_features = available
        self.args = ("requested map layers are not available for this installation",)

    def response_detail(self) -> dict[str, Any]:
        return {**super().response_detail(), "requestedFeatures": list(self.requested_features),
                "availableFeatures": list(self.available_features)}


class NearbyCoverageLimitError(ValueError):
    code = "nearby_coverage_exceeded"


def source_selection_bounds(
    geometry: NormalizedGeometry, request: dict[str, Any], *, repo_root: Path | None = None,
) -> Bounds:
    """Cover the worker's input window while preserving the original request geometry."""
    from types import SimpleNamespace

    from .building_scope import (
        BUILDING_MAX_GEOMETRY_BUFFER_METERS,
        GLOBAL_BUILDING_MAX_OUTPUT_BLOCKS,
        BuildingScopeError,
        nearby_output_blocks,
        selection_output_blocks,
    )
    from .map_buildings import building_preprocessing_scope_mode, load_building_calibration_window
    from .map_labels import renderer_format_version
    from .reuse import aligned_processing_bounds, expanded_building_source_bounds
    from .topography_artifacts import renderer_has_buildings

    selection = SimpleNamespace(geometry=geometry)
    version = renderer_format_version(request)
    if not renderer_has_buildings(version):
        return aligned_processing_bounds(selection)

    mode = building_preprocessing_scope_mode()
    legacy = mode in {"shadow", "legacy"}
    blocks = ()
    try:
        if version == 5:
            blocks = nearby_output_blocks(selection)
        elif not legacy and geometry.mode == GeometryMode.ROUTE_CORRIDOR:
            # At high latitudes the projected corridor can reach beyond its bounding box.
            blocks = selection_output_blocks(selection, GLOBAL_BUILDING_MAX_OUTPUT_BLOCKS)
    except BuildingScopeError as exc:
        if version != 5 or exc.code != "building_scope_exceeded":
            raise ValueError(str(exc)) from exc
        raise NearbyCoverageLimitError(
            "POI map coverage exceeds "
            f"{GLOBAL_BUILDING_MAX_OUTPUT_BLOCKS} map blocks"
        ) from exc

    aligned = aligned_processing_bounds(
        selection, complete_blocks=True, output_blocks=blocks,
        # Keep the same source through relation-closure retries.
        buffer_meters=0 if legacy else BUILDING_MAX_GEOMETRY_BUFFER_METERS,
    )
    if not legacy:
        return aligned
    calibration = load_building_calibration_window(
        (repo_root or Path(__file__).resolve().parents[3]) / "tools/OSM_Extract/conf/building_height_rules.yaml"
    )
    return expanded_building_source_bounds(
        aligned, cell_size_meters=calibration.cell_size_meters, halo_cells=calibration.halo_cells,
    )


def _serialized(method):
    @wraps(method)
    def locked(self, *args, **kwargs):
        with self._queue_lock():
            return method(self, *args, **kwargs)
    return locked


class JobStore:
    _local_queue_locks_guard = threading.Lock()
    _local_queue_locks: dict[str, threading.Lock] = {}
    _held_queue_locks = threading.local()
    _local_client_request_locks_guard = threading.Lock()
    _local_client_request_locks: dict[str, threading.Lock] = {}
    _local_artifact_locks_guard = threading.Lock()
    _local_artifact_locks: dict[str, threading.Lock] = {}

    def __init__(
        self,
        root: str | Path,
        *,
        lock_stale_seconds: float = 300.0,
        admission_policy: QueueAdmissionPolicy | None = None,
    ):
        self.root = Path(root)
        self.root.mkdir(parents=True, exist_ok=True)
        self.lock_path = self.root / ".queue.lock"
        self.artifact_lock_root = self.root / ".artifact-locks"
        self.artifact_lock_root.mkdir(exist_ok=True)
        self.client_request_index_root = self.root / ".client-requests"
        self.client_request_index_root.mkdir(exist_ok=True)
        self.installation_index_root = self.root / ".installations"
        self.installation_index_root.mkdir(exist_ok=True)
        self.map_id_index_root = self.root / ".map-ids"
        self.map_id_index_root.mkdir(exist_ok=True)
        self.active_index_root = self.root / ".active-jobs"
        self.active_index_root.mkdir(exist_ok=True)
        self.pending_write_root = self.root / ".pending-writes"
        self.pending_write_root.mkdir(exist_ok=True)
        self.artifact_gc_cursor_path = self.root / ".artifact-gc-cursor"
        self.lock_stale_seconds = lock_stale_seconds
        self.admission_policy = admission_policy
        self._rebuild_lookup_indexes()

    @_serialized
    def save(self, job: MapJob) -> None:
        # Persist intent before changing canonical data. Every process repairs
        # incomplete publication before consulting any derived lookup index.
        intent = self.pending_write_root / self._path(job.job_id).name
        self._durable_write(intent, json.dumps(job.to_dict(include_internal=True)))
        self._publish_job(job)
        intent.unlink()
        self._sync_directory(self.pending_write_root)

    @staticmethod
    def _sync_directory(path: Path) -> None:
        descriptor = os.open(path, os.O_RDONLY)
        try:
            os.fsync(descriptor)
        finally:
            os.close(descriptor)

    @classmethod
    def _durable_write(cls, path: Path, contents: str) -> None:
        temporary = path.with_suffix(".tmp")
        with temporary.open("w") as stream:
            stream.write(contents + "\n")
            stream.flush()
            os.fsync(stream.fileno())
        temporary.replace(path)
        cls._sync_directory(path.parent)

    def _publish_job(self, job: MapJob) -> None:
        path = self._path(job.job_id)
        self._durable_write(path, json.dumps(job.to_dict(include_internal=True), indent=2, sort_keys=True))
        self._index_job_ownership(job)
        self._index_map_id(job)
        self._index_client_request(job)
        self._index_active_status(job)

    def _recover_pending_writes(self) -> None:
        # Bounded by incomplete writes, never by the historical job count.
        intents = []
        for path in self.pending_write_root.glob("*.json"):
            intents.append(path)
            if len(intents) > 256:
                raise RuntimeError("too many incomplete job writes; repair required")
        for path in intents:
            job = MapJob.from_dict(json.loads(path.read_text()))
            if path.name != self._path(job.job_id).name:
                raise ValueError("invalid pending job identity")
            self._publish_job(job)
            path.unlink()
            self._sync_directory(self.pending_write_root)

    @_serialized
    def get(self, job_id: str) -> MapJob:
        path = self._path(job_id)
        if not path.exists():
            raise KeyError(job_id)
        return MapJob.from_dict(json.loads(path.read_text()))

    def list(self) -> list[MapJob]:
        jobs, _ = self.list_with_failures()
        return jobs

    @_serialized
    def list_with_failures(
        self,
    ) -> tuple[list[MapJob], list[tuple[Path, Exception]]]:
        """Enumerate usable records without letting one corrupt file starve peers."""
        jobs: list[MapJob] = []
        failures: list[tuple[Path, Exception]] = []
        for path in sorted(self.root.glob("*.json")):
            try:
                jobs.append(MapJob.from_dict(json.loads(path.read_text())))
            except Exception as exc:
                failures.append((path, exc))
        return jobs, failures

    def _list_for_destructive_cleanup(self) -> list[MapJob]:
        jobs, failures = self.list_with_failures()
        if failures:
            raise JobRecordEnumerationError(failures)
        return jobs

    @_serialized
    def list_for_installation(self, client_installation_id: str) -> list[MapJob]:
        """Read only records named by the per-installation lookup index."""
        matches: list[MapJob] = []
        index_root = self._installation_index_path(client_installation_id)
        for path in sorted(index_root.glob("*.idx")):
            try:
                entry = json.loads(path.read_text())
                if entry.get("clientInstallationId") != client_installation_id:
                    continue
                job = self.get(entry["jobId"])
            except Exception:
                continue
            if job.client_installation_id == client_installation_id:
                matches.append(job)
        return matches

    @_serialized
    def list_for_map_id(self, map_id: str) -> list[MapJob]:
        matches: list[MapJob] = []
        index_root = self._map_id_index_path(map_id)
        for path in sorted(index_root.glob("*.idx")):
            try:
                entry = json.loads(path.read_text())
                if entry.get("mapId") != map_id:
                    continue
                job = self.get(entry["jobId"])
            except Exception:
                continue
            if job.map_id == map_id:
                matches.append(job)
        return matches

    @_serialized
    def list_active(self) -> list[MapJob]:
        active: list[MapJob] = []
        for path in sorted(self.active_index_root.glob("*.idx")):
            try:
                job = self.get(path.stem)
            except Exception:
                continue
            if job.status in ACTIVE_STATUSES:
                active.append(job)
        return active

    @contextmanager
    def lock_artifact_references(self):
        """Hold the queue lock while artifact references are inspected and pruned."""
        with self._queue_lock():
            yield self._list_for_destructive_cleanup()

    @contextmanager
    def lock_job_creation(self):
        with self._queue_lock():
            yield

    @contextmanager
    def lock_job_records(self):
        """Fence maintenance decisions against job creation and transitions."""
        with self._queue_lock():
            yield

    def save_if_client_request_absent(self, job: MapJob) -> MapJob:
        if not job.client_installation_id or not job.client_request_id:
            raise ValueError("job is missing client idempotency metadata")
        with self._queue_lock():
            existing = self.get_by_client_request(
                job.client_installation_id,
                job.client_request_id,
            )
            if existing is not None:
                if existing.request != job.request:
                    raise ValueError("clientRequestId was already used for a different map request")
                return existing
            self.save(job)
            return job

    @_serialized
    def get_by_client_request(
        self,
        client_installation_id: str,
        client_request_id: str,
    ) -> MapJob | None:
        path = self._client_request_index_path(
            client_installation_id,
            client_request_id,
        )
        if not path.exists():
            return None
        try:
            job = self.get(path.read_text().strip())
        except Exception:
            return None
        if (
            job.client_installation_id != client_installation_id
            or job.client_request_id != client_request_id
        ):
            return None
        return job

    @contextmanager
    def lock_client_request(
        self,
        client_installation_id: str,
        client_request_id: str,
    ):
        digest = self._client_request_index_path(
            client_installation_id,
            client_request_id,
        ).stem
        # A fixed stripe set keeps rejected unique request IDs from creating
        # unbounded lock files or in-process lock objects.
        lock_path = self.client_request_index_root / f"{digest[:2]}.lock"
        local_key = str(lock_path.resolve())
        with self._local_client_request_locks_guard:
            local_lock = self._local_client_request_locks.setdefault(
                local_key,
                threading.Lock(),
            )
        with local_lock:
            descriptor = os.open(lock_path, os.O_CREAT | os.O_RDWR, 0o600)
            try:
                fcntl.flock(descriptor, fcntl.LOCK_EX)
                yield
            finally:
                fcntl.flock(descriptor, fcntl.LOCK_UN)
                os.close(descriptor)

    def _rebuild_lookup_indexes(self) -> None:
        """Index existing records once at startup so public lookups stay bounded."""
        with self._queue_lock():
            for path in sorted(self.root.glob("*.json")):
                try:
                    job = MapJob.from_dict(json.loads(path.read_text()))
                except Exception:
                    continue
                self._index_job_ownership(job)
                self._index_map_id(job)
                self._index_client_request(job)
                self._index_active_status(job)

    def _index_job_ownership(self, job: MapJob) -> None:
        if not job.client_installation_id:
            return
        root = self._installation_index_path(job.client_installation_id)
        root.mkdir(exist_ok=True)
        self._sync_directory(root.parent)
        path = root / f"{job.job_id}.idx"
        self._durable_write(path,
            json.dumps(
                {
                    "clientInstallationId": job.client_installation_id,
                    "jobId": job.job_id,
                },
                separators=(",", ":"),
            )
            + "\n"
        )

    def _index_map_id(self, job: MapJob) -> None:
        if not job.map_id:
            return
        root = self._map_id_index_path(job.map_id)
        root.mkdir(exist_ok=True)
        self._sync_directory(root.parent)
        path = root / f"{job.job_id}.idx"
        self._durable_write(path,
            json.dumps(
                {"mapId": job.map_id, "jobId": job.job_id},
                separators=(",", ":"),
            )
            + "\n"
        )

    def _index_active_status(self, job: MapJob) -> None:
        path = self.active_index_root / f"{job.job_id}.idx"
        if job.status not in ACTIVE_STATUSES:
            path.unlink(missing_ok=True)
            self._sync_directory(path.parent)
            return
        self._durable_write(path, job.job_id)

    def _index_client_request(self, job: MapJob) -> None:
        if not job.client_installation_id or not job.client_request_id:
            return
        path = self._client_request_index_path(
            job.client_installation_id,
            job.client_request_id,
        )
        self._durable_write(path, job.job_id)

    def _client_request_index_path(
        self,
        client_installation_id: str,
        client_request_id: str,
    ) -> Path:
        digest = hashlib.sha256(
            json.dumps(
                [client_installation_id, client_request_id],
                separators=(",", ":"),
            ).encode("utf-8")
        ).hexdigest()
        return self.client_request_index_root / f"{digest}.idx"

    def _installation_index_path(self, client_installation_id: str) -> Path:
        digest = hashlib.sha256(client_installation_id.encode("utf-8")).hexdigest()
        return self.installation_index_root / digest

    def _map_id_index_path(self, map_id: str) -> Path:
        digest = hashlib.sha256(map_id.encode("utf-8")).hexdigest()
        return self.map_id_index_root / digest

    def update_status(
        self,
        job_id: str,
        status: JobStatus,
        *,
        error: str | None = None,
        error_code: str | None = None,
        map_id: str | None = None,
        pack_path: str | None = None,
        pack_bytes: int | None = None,
        artifacts: list[ArtifactRecord] | None = None,
        artifact_metrics: dict[str, Any] | None = None,
        build_cache_key: str | None = None,
        build_cache_aliases: list[str] | None = None,
        build_identity_derivation: dict[str, Any] | None = None,
        build_compatibility_key: str | None = None,
        reuse_strategy: str | None = None,
        reuse_source_job_id: str | None = None,
        worker_id: str | None = None,
        event: str | None = None,
        finished: bool = False,
    ) -> MapJob:
        with self._queue_lock():
            return self._update_status_unlocked(
                job_id,
                status,
                error=error,
                error_code=error_code,
                map_id=map_id,
                pack_path=pack_path,
                pack_bytes=pack_bytes,
                artifacts=artifacts,
                artifact_metrics=artifact_metrics,
                build_cache_key=build_cache_key,
                build_cache_aliases=build_cache_aliases,
                build_identity_derivation=build_identity_derivation,
                build_compatibility_key=build_compatibility_key,
                reuse_strategy=reuse_strategy,
                reuse_source_job_id=reuse_source_job_id,
                worker_id=worker_id,
                event=event,
                finished=finished,
            )

    @staticmethod
    def _require_live_claim(job: MapJob, worker_id: str) -> None:
        # Retain the last worker for diagnostics and queued retry estimates.
        # Ownership requires a live running attempt, even with a matching ID.
        if (job.worker_id != worker_id or job.scheduler_yielded
                or job.status not in ACTIVE_STATUSES or job.status == JobStatus.QUEUED):
            raise RuntimeError("job is owned by another worker or has no active claim")

    def update_status_unless_cancelled(
        self,
        job_id: str,
        status: JobStatus,
        *,
        error: str | None = None,
        error_code: str | None = None,
        map_id: str | None = None,
        pack_path: str | None = None,
        pack_bytes: int | None = None,
        artifacts: list[ArtifactRecord] | None = None,
        artifact_metrics: dict[str, Any] | None = None,
        build_cache_key: str | None = None,
        build_cache_aliases: list[str] | None = None,
        build_identity_derivation: dict[str, Any] | None = None,
        build_compatibility_key: str | None = None,
        reuse_strategy: str | None = None,
        reuse_source_job_id: str | None = None,
        worker_id: str | None = None,
        event: str | None = None,
        finished: bool = False,
    ) -> MapJob:
        with self._queue_lock():
            current = self.get(job_id)
            if current.status == JobStatus.CANCELLED:
                raise RuntimeError("job was cancelled")
            if worker_id is not None:
                self._require_live_claim(current, worker_id)
            return self._update_status_unlocked(
                job_id,
                status,
                error=error,
                error_code=error_code,
                map_id=map_id,
                pack_path=pack_path,
                pack_bytes=pack_bytes,
                artifacts=artifacts,
                artifact_metrics=artifact_metrics,
                build_cache_key=build_cache_key,
                build_cache_aliases=build_cache_aliases,
                build_identity_derivation=build_identity_derivation,
                build_compatibility_key=build_compatibility_key,
                reuse_strategy=reuse_strategy,
                reuse_source_job_id=reuse_source_job_id,
                worker_id=worker_id,
                event=event,
                finished=finished,
            )

    def _update_status_unlocked(
        self,
        job_id: str,
        status: JobStatus,
        *,
        error: str | None = None,
        error_code: str | None = None,
        map_id: str | None = None,
        pack_path: str | None = None,
        pack_bytes: int | None = None,
        artifacts: list[ArtifactRecord] | None = None,
        artifact_metrics: dict[str, Any] | None = None,
        build_cache_key: str | None = None,
        build_cache_aliases: list[str] | None = None,
        build_identity_derivation: dict[str, Any] | None = None,
        build_compatibility_key: str | None = None,
        reuse_strategy: str | None = None,
        reuse_source_job_id: str | None = None,
        pending_artifact_keys: list[str] | None = None,
        artifact_gc_keys: list[str] | None = None,
        worker_id: str | None = None,
        event: str | None = None,
        finished: bool = False,
    ) -> MapJob:
        job = self.get(job_id)
        previous_status = job.status
        job.status = status
        job.scheduler_yielded = False
        job.updated_at = utc_now_iso()
        job.error = error
        job.error_code = error_code
        if previous_status != status and status in {JobStatus.QUEUED, JobStatus.VALIDATING}:
            job.progress_completed = None
            job.progress_total = None
            job.progress_phase = None
            job.progress_unit = None
            job.progress_completed_units = None
            job.progress_total_units = None
            job.progress_indeterminate = None
        if status in {JobStatus.VALIDATING, JobStatus.RESOLVING_SOURCE, JobStatus.EXTRACTING_PBF} and job.started_at is None:
            job.started_at = job.updated_at
        if (
            status in {JobStatus.READY, JobStatus.EXPIRED}
            and previous_status == JobStatus.READY
            and job.finished_at is not None
        ):
            # READY metadata may be refreshed after completion. Keep the
            # immutable completion timestamp used by artifact retention.
            pass
        elif finished or status in {JobStatus.READY, JobStatus.FAILED, JobStatus.EXPIRED, JobStatus.CANCELLED}:
            job.finished_at = job.updated_at
        else:
            job.finished_at = None
        if map_id is not None:
            job.map_id = map_id
        if pack_path is not None:
            job.pack_path = pack_path
        if pack_bytes is not None:
            job.pack_bytes = pack_bytes
        if artifacts is not None:
            job.artifacts = list(artifacts)
        if artifact_metrics is not None:
            job.artifact_metrics = dict(artifact_metrics)
        if build_cache_key is not None:
            job.build_cache_key = build_cache_key
        if build_cache_aliases is not None:
            job.build_cache_aliases = list(build_cache_aliases)
            if not job.build_cache_aliases and build_identity_derivation is None:
                job.build_identity_derivation = None
        if build_identity_derivation is not None:
            job.build_identity_derivation = dict(build_identity_derivation)
        if build_compatibility_key is not None:
            job.build_compatibility_key = build_compatibility_key
        if reuse_strategy is not None:
            job.reuse_strategy = reuse_strategy
        if reuse_source_job_id is not None:
            job.reuse_source_job_id = reuse_source_job_id
        if pending_artifact_keys is not None:
            job.pending_artifact_keys = list(pending_artifact_keys)
        if artifact_gc_keys is not None:
            job.artifact_gc_keys = list(artifact_gc_keys)
        if worker_id is not None:
            job.worker_id = worker_id
        should_drop_preview_geometry = status in {
            JobStatus.READY,
            JobStatus.EXPIRED,
            JobStatus.CANCELLED,
        } or (
            status == JobStatus.FAILED
            and job.attempts >= job.max_attempts
        )
        if should_drop_preview_geometry and job.source_region.preview_geometry is not None:
            job.source_region = replace(
                job.source_region,
                preview_geometry=None,
            )
        if event or previous_status != status:
            job_event = {
                "at": job.updated_at,
                "status": status.value,
                "message": event or f"entered {status.value}",
            }
            if error_code is not None:
                job_event["errorCode"] = error_code
            job.events.append(job_event)
        self.save(job)
        return job

    def update_progress_unless_cancelled(
        self,
        job_id: str,
        completed: int,
        total: int,
        *,
        worker_id: str | None = None,
    ) -> MapJob:
        if total <= 0:
            raise ValueError("progress total must be positive")
        with self._queue_lock():
            job = self.get(job_id)
            if job.status == JobStatus.CANCELLED:
                raise RuntimeError("job was cancelled")
            if worker_id is not None:
                self._require_live_claim(job, worker_id)
            job.progress_completed = max(0, min(int(completed), int(total)))
            job.progress_total = int(total)
            job.progress_phase = "block_encoding"
            job.progress_unit = "blocks"
            job.progress_completed_units = job.progress_completed
            job.progress_total_units = job.progress_total
            job.progress_indeterminate = False
            job.updated_at = utc_now_iso()
            if worker_id is not None:
                job.worker_id = worker_id
            self.save(job)
            return job

    def update_phase_progress_unless_cancelled(
        self,
        job_id: str,
        *,
        phase: str,
        unit: str,
        completed: int | None,
        total: int | None,
        completed_blocks: int | None,
        total_blocks: int | None,
        indeterminate: bool,
        worker_id: str | None = None,
    ) -> MapJob:
        if (
            not re.fullmatch(r"[a-z][a-z0-9_]{0,63}", phase)
            or not re.fullmatch(r"[a-z][a-z0-9_]{0,63}", unit)
            or not isinstance(indeterminate, bool)
            or (total is None) != (completed is None)
            or (total_blocks is None) != (completed_blocks is None)
            or (
                total is not None
                and (
                    isinstance(total, bool)
                    or isinstance(completed, bool)
                    or int(total) <= 0
                    or int(completed) < 0
                    or int(completed) > int(total)
                )
            )
            or (
                total_blocks is not None
                and (
                    isinstance(total_blocks, bool)
                    or isinstance(completed_blocks, bool)
                    or int(total_blocks) <= 0
                    or int(completed_blocks) < 0
                    or int(completed_blocks) > int(total_blocks)
                )
            )
        ):
            raise ValueError("structured progress is invalid")
        with self._queue_lock():
            job = self.get(job_id)
            if job.status == JobStatus.CANCELLED:
                raise RuntimeError("job was cancelled")
            if worker_id is not None:
                self._require_live_claim(job, worker_id)
            job.progress_phase = phase
            job.progress_unit = unit
            job.progress_completed_units = (
                max(0, min(int(completed), int(total)))
                if total is not None
                else None
            )
            job.progress_total_units = int(total) if total is not None else None
            job.progress_completed = (
                max(0, min(int(completed_blocks), int(total_blocks)))
                if total_blocks is not None
                else None
            )
            job.progress_total = (
                int(total_blocks) if total_blocks is not None else None
            )
            job.progress_indeterminate = indeterminate
            job.updated_at = utc_now_iso()
            if worker_id is not None:
                job.worker_id = worker_id
            self.save(job)
            return job

    def add_pending_artifact_unless_cancelled(
        self,
        job_id: str,
        object_key: str,
        *,
        worker_id: str,
    ) -> MapJob:
        with self._artifact_key_lock(object_key):
            with self._queue_lock():
                job = self.get(job_id)
                if job.status == JobStatus.CANCELLED:
                    raise RuntimeError("job was cancelled")
                self._require_live_claim(job, worker_id)
                if object_key not in job.pending_artifact_keys:
                    job.pending_artifact_keys.append(object_key)
                    job.artifact_gc_keys = [
                        key for key in job.artifact_gc_keys if key != object_key
                    ]
                    job.updated_at = utc_now_iso()
                    self.save(job)
                return job

    @contextmanager
    def artifact_publication_lease(
        self,
        job_id: str,
        object_key: str,
        *,
        worker_id: str,
    ):
        """Fence publication against GC from registration through object PUT."""
        with self._artifact_key_lock(object_key):
            with self._queue_lock():
                job = self.get(job_id)
                if job.status == JobStatus.CANCELLED:
                    raise RuntimeError("job was cancelled")
                self._require_live_claim(job, worker_id)
                if object_key not in job.pending_artifact_keys:
                    job.pending_artifact_keys.append(object_key)
                job.artifact_gc_keys = [
                    key for key in job.artifact_gc_keys if key != object_key
                ]
                job.updated_at = utc_now_iso()
                self.save(job)
            yield

    @contextmanager
    def catalog_deletion_lease(self, object_key: str):
        """Share publication/GC exclusion while allowing unrelated job updates."""
        with self._artifact_key_lock(object_key):
            with self._queue_lock():
                jobs = self._list_for_destructive_cleanup()
                pending = any(object_key in job.pending_artifact_keys for job in jobs)
                references = [
                    (job, artifact)
                    for job in jobs for artifact in job.artifacts
                    if artifact.object_key == object_key
                ]
            yield pending, references

    def queue_terminal_pending_artifacts(self, job_id: str) -> int:
        terminal_statuses = {JobStatus.FAILED, JobStatus.CANCELLED, JobStatus.EXPIRED}
        with self._queue_lock():
            target = self.get(job_id)
            if target.status not in terminal_statuses:
                raise RuntimeError("pending artifacts may only be cleaned for a terminal job")
            candidates = set(target.pending_artifact_keys) | set(target.artifact_gc_keys)
            target.artifact_gc_keys = sorted(
                set(target.artifact_gc_keys) | candidates
            )
            target.pending_artifact_keys = []
            self.save(target)
        return len(candidates)

    def cleanup_artifact_garbage(
        self,
        artifact_store,
        *,
        object_keys=None,
        max_items: int | None = None,
    ) -> int:
        """Retry durable object GC without holding the global job queue lock."""
        if max_items is not None and max_items <= 0:
            raise ValueError("artifact GC item limit must be positive")
        terminal_statuses = {JobStatus.FAILED, JobStatus.CANCELLED, JobStatus.EXPIRED}
        with self._queue_lock():
            jobs = self._list_for_destructive_cleanup()
            staging_budget = max_items
            for job in jobs:
                if staging_budget == 0:
                    break
                changed = False
                if job.status in terminal_statuses and job.pending_artifact_keys:
                    pending_to_stage = job.pending_artifact_keys[
                        :staging_budget
                    ] if staging_budget is not None else job.pending_artifact_keys
                    job.artifact_gc_keys = sorted(
                        set(job.artifact_gc_keys) | set(pending_to_stage)
                    )
                    job.pending_artifact_keys = job.pending_artifact_keys[
                        len(pending_to_stage):
                    ]
                    if staging_budget is not None:
                        staging_budget -= len(pending_to_stage)
                    changed = True
                if (
                    job.status == JobStatus.EXPIRED
                    and job.artifacts
                    # Even a failed send may have committed remotely.
                    and job.catalog_publication_state is None
                    and staging_budget != 0
                ):
                    artifacts_to_stage = job.artifacts[
                        :staging_budget
                    ] if staging_budget is not None else job.artifacts
                    expired_keys = {
                        artifact.object_key for artifact in artifacts_to_stage
                    }
                    job.artifact_gc_keys = sorted(
                        set(job.artifact_gc_keys) | expired_keys
                    )
                    job.artifacts = job.artifacts[len(artifacts_to_stage):]
                    if staging_budget is not None:
                        staging_budget -= len(artifacts_to_stage)
                    changed = True
                if changed:
                    self.save(job)
            durable_candidates = {
                key for job in jobs for key in job.artifact_gc_keys
            }
            candidates = (
                durable_candidates
                if object_keys is None
                else durable_candidates & set(object_keys)
            )
            ordered_candidates = sorted(candidates)
            if max_items is not None and ordered_candidates:
                try:
                    cursor = self.artifact_gc_cursor_path.read_text().strip()
                except OSError:
                    cursor = ""
                after_cursor = [key for key in ordered_candidates if key > cursor]
                through_cursor = [key for key in ordered_candidates if key <= cursor]
                ordered_candidates = (after_cursor + through_cursor)[:max_items]
                self.artifact_gc_cursor_path.write_text(ordered_candidates[-1])

        removed = 0
        failures: list[tuple[str, Exception]] = []
        for object_key in ordered_candidates:
            try:
                with self._artifact_key_lock(object_key):
                    with self._queue_lock():
                        jobs = self._list_for_destructive_cleanup()
                        protected = any(
                            object_key in job.pending_artifact_keys
                            or (
                                (
                                    job.status != JobStatus.EXPIRED
                                    or job.catalog_publication_state is not None
                                )
                                and any(
                                    artifact.object_key == object_key
                                    for artifact in job.artifacts
                                )
                            )
                            for job in jobs
                        )
                        if protected:
                            self._remove_gc_key_unlocked(jobs, object_key)
                            continue
                    deleted = artifact_store.delete(object_key)
                    # Count the physical deletion before clearing durable GC
                    # metadata. If that bookkeeping fails, the retained key is
                    # retried later but this iteration still reports the exact
                    # deletion progress.
                    if deleted:
                        removed += 1
                    with self._queue_lock():
                        self._remove_gc_key_unlocked(
                            self._list_for_destructive_cleanup(),
                            object_key,
                        )
            except Exception as exc:
                failures.append((object_key, exc))
                continue
        if failures:
            raise ArtifactGarbageCollectionError(
                removed=removed,
                failures=failures,
            )
        return removed

    def _remove_gc_key_unlocked(self, jobs: list[MapJob], object_key: str) -> None:
        for job in jobs:
            if object_key not in job.artifact_gc_keys:
                continue
            job.artifact_gc_keys = [
                key for key in job.artifact_gc_keys if key != object_key
            ]
            self.save(job)

    def set_build_keys_unless_cancelled(
        self,
        job_id: str,
        *,
        worker_id: str,
        build_cache_key: str,
        build_compatibility_key: str,
        building_preprocessing_inputs: dict[str, Any] | None = None,
    ) -> MapJob:
        with self._queue_lock():
            job = self.get(job_id)
            if job.status == JobStatus.CANCELLED:
                raise RuntimeError("job was cancelled")
            self._require_live_claim(job, worker_id)
            job.build_cache_key = build_cache_key
            job.build_compatibility_key = build_compatibility_key
            if building_preprocessing_inputs is not None:
                if (
                    job.building_preprocessing_inputs is not None
                    and job.building_preprocessing_inputs
                    != building_preprocessing_inputs
                ):
                    raise RuntimeError(
                        "building preprocessing inputs changed after reservation"
                    )
                job.building_preprocessing_inputs = deepcopy(
                    building_preprocessing_inputs
                )
            job.updated_at = utc_now_iso()
            self.save(job)
            return job

    def freeze_building_preprocessing_inputs_unless_cancelled(
        self,
        job_id: str,
        *,
        worker_id: str,
        building_preprocessing_inputs: dict[str, Any],
        building_preprocessing_runtime: dict[str, Any] | None = None,
    ) -> MapJob:
        with self._queue_lock():
            job = self.get(job_id)
            if job.status == JobStatus.CANCELLED:
                raise RuntimeError("job was cancelled")
            self._require_live_claim(job, worker_id)
            if (
                job.building_preprocessing_inputs is not None
                and job.building_preprocessing_inputs
                != building_preprocessing_inputs
            ):
                raise RuntimeError(
                    "building preprocessing inputs changed after reservation"
                )
            job.building_preprocessing_inputs = deepcopy(
                building_preprocessing_inputs
            )
            if building_preprocessing_runtime is not None:
                job.building_preprocessing_runtime = deepcopy(
                    building_preprocessing_runtime
                )
            job.updated_at = utc_now_iso()
            self.save(job)
            return job

    def use_source_fallback(self, job_id: str, *, worker_id: str, reason: str) -> MapJob:
        """Switch only before reserving build identity, including on retries."""
        with self._queue_lock():
            job = self.get(job_id)
            self._require_live_claim(job, worker_id)
            source = job.source_region
            if (not source.parts or not source.fallback or job.build_cache_key
                    or job.building_preprocessing_inputs is not None):
                raise RuntimeError("no safe source fallback before build reservation")
            job.source_region = source.fallback
            job.updated_at = utc_now_iso()
            job.events.append({
                "at": job.updated_at, "status": job.status.value,
                "message": f"Using {source.fallback.id} after combined source failed: {reason}",
            })
            self.save(job)
            return job

    def freeze_building_preprocessing_mode_unless_cancelled(
        self,
        job_id: str,
        *,
        worker_id: str,
        building_preprocessing_mode: str,
    ) -> MapJob:
        if building_preprocessing_mode not in {
            "legacy",
            "shadow",
            "selected",
            "chunked_allowlist",
            "chunked",
        }:
            raise ValueError("building preprocessing mode is invalid")
        with self._queue_lock():
            job = self.get(job_id)
            if job.status == JobStatus.CANCELLED:
                raise RuntimeError("job was cancelled")
            self._require_live_claim(job, worker_id)
            if (
                job.building_preprocessing_mode is not None
                and job.building_preprocessing_mode
                != building_preprocessing_mode
            ):
                raise RuntimeError(
                    "building preprocessing rollout mode changed after reservation"
                )
            job.building_preprocessing_mode = building_preprocessing_mode
            job.updated_at = utc_now_iso()
            self.save(job)
            return job

    def update_preparation_estimate_unless_cancelled(
        self,
        job_id: str,
        *,
        preparation_estimate: dict[str, Any],
        estimator_context: dict[str, Any],
        worker_id: str | None = None,
    ) -> MapJob:
        """Atomically persist advisory ETA state without touching build identity."""
        from .preparation_estimates import (
            validate_estimator_context,
            validate_preparation_estimate,
        )

        estimate = validate_preparation_estimate(preparation_estimate)
        context = validate_estimator_context(estimator_context)
        with self._queue_lock():
            job = self.get(job_id)
            if job.status == JobStatus.CANCELLED:
                raise RuntimeError("job was cancelled")
            if job.status not in ACTIVE_STATUSES:
                raise RuntimeError("job is terminal")
            if worker_id is not None and job.worker_id != worker_id:
                raise RuntimeError("job is owned by another worker")
            previous = job.preparation_estimate
            previous_revision = int(previous.get("revision", 0)) if previous else 0
            previous_attempt = int(previous.get("attempt", 0)) if previous else 0
            if estimate["revision"] != previous_revision + 1:
                raise RuntimeError("preparation estimate revision is not monotonic")
            if (
                estimate["attempt"] < previous_attempt
                or estimate["attempt"] != job.attempts
            ):
                raise RuntimeError("preparation estimate attempt is not monotonic")
            job.preparation_estimate = estimate
            job.preparation_estimator_context = context
            job.updated_at = utc_now_iso()
            self.save(job)
            return job

    def find_exact_reuse_candidate(
        self,
        *,
        job_id: str,
        build_cache_key: str,
    ) -> MapJob | None:
        with self._queue_lock():
            candidates = [
                job
                for job in self.list()
                if job.job_id != job_id
                and job.status == JobStatus.READY
                and (
                    job.build_cache_key == build_cache_key
                    or build_cache_key in job.build_cache_aliases
                )
                and job.map_id
                and (
                    (job.pack_path and Path(job.pack_path).is_file())
                    or any(artifact.format == "zip-stored-v1" for artifact in job.artifacts)
                )
            ]
            return max(candidates, key=lambda value: value.created_at) if candidates else None

    def find_subset_reuse_candidates(
        self,
        child: MapJob,
        *,
        build_compatibility_key: str,
    ) -> list[MapJob]:
        with self._queue_lock():
            candidates = [
                job
                for job in self.list()
                if job.job_id != child.job_id
                and job.status == JobStatus.READY
                and job.build_compatibility_key == build_compatibility_key
                and job.map_id
                and job.pack_path
                and Path(job.pack_path).is_file()
                and parent_contains_child_blocks(job, child)
            ]
        return sorted(
            candidates,
            key=lambda value: (value.geometry.area_km2, value.created_at),
        )

    def complete_exact_reuse(
        self,
        job_id: str,
        *,
        worker_id: str,
        source_job_id: str,
        build_cache_key: str,
        build_compatibility_key: str,
        building_observability: dict[str, Any] | None = None,
    ) -> MapJob | None:
        """Atomically reference a compatible ready job, or return None if it vanished."""
        with self._queue_lock():
            job = self.get(job_id)
            source = self.get(source_job_id)
            if job.status == JobStatus.CANCELLED:
                raise RuntimeError("job was cancelled")
            self._require_live_claim(job, worker_id)
            if (
                source.status != JobStatus.READY
                or (
                    source.build_cache_key != build_cache_key
                    and build_cache_key not in source.build_cache_aliases
                )
                or source.build_compatibility_key != build_compatibility_key
                or not source.map_id
                or not (
                    (source.pack_path and Path(source.pack_path).is_file())
                    or any(artifact.format == "zip-stored-v1" for artifact in source.artifacts)
                )
            ):
                return None
            immediate_source_metrics = deepcopy(source.artifact_metrics or {})
            artifact_source_metrics = deepcopy(
                immediate_source_metrics.get(
                    "sourceArtifactMetrics", immediate_source_metrics
                )
            )
            artifact_metrics = {
                **artifact_source_metrics,
                "reuseStrategy": "exact",
                "reuseSourceJobId": source.job_id,
                "sourceArtifactMetrics": artifact_source_metrics,
            }
            runtime = job.building_preprocessing_runtime or {}
            calibration_runtime = runtime.get("calibrationGeneration")
            current_building_timings: dict[str, float] = {}
            exact_runtime: dict[str, Any] = {}
            if isinstance(calibration_runtime, dict):
                duration = calibration_runtime.get("durationSeconds")
                if (
                    isinstance(duration, (int, float))
                    and not isinstance(duration, bool)
                    and math.isfinite(float(duration))
                    and duration >= 0
                ):
                    current_building_timings["calibrationGeneration"] = float(
                        duration
                    )
                exact_runtime["calibrationGeneration"] = {
                    key: calibration_runtime[key]
                    for key in (
                        "cacheOutcome",
                        "cellsRequested",
                        "cellsHits",
                        "cellsMisses",
                        "cellsRebuilt",
                        "durationSeconds",
                    )
                    if key in calibration_runtime
                }
            artifact_metrics["buildingPhaseTimings"] = current_building_timings
            current_observability = {
                key: int(building_observability[key])
                for key in (
                    "firstProgressMilliseconds",
                    "cacheWaitMilliseconds",
                )
                if isinstance(building_observability, dict)
                and isinstance(building_observability.get(key), int)
                and not isinstance(building_observability.get(key), bool)
                and building_observability[key] >= 0
            }
            artifact_metrics["buildingObservability"] = current_observability
            artifact_metrics["exactReuse"] = {
                **exact_runtime,
                "sourceJobId": source.job_id,
                "sourceMapId": source.map_id,
                "buildCacheKey": source.build_cache_key,
            }
            return self._update_status_unlocked(
                job_id,
                JobStatus.READY,
                map_id=source.map_id,
                pack_path=(source.pack_path if source.pack_path and Path(source.pack_path).is_file() else None),
                pack_bytes=source.pack_bytes,
                artifacts=source.artifacts,
                artifact_metrics=artifact_metrics,
                build_cache_key=source.build_cache_key,
                build_cache_aliases=source.build_cache_aliases,
                build_identity_derivation=source.build_identity_derivation,
                build_compatibility_key=source.build_compatibility_key,
                reuse_strategy="exact",
                reuse_source_job_id=source.job_id,
                pending_artifact_keys=[],
                worker_id=worker_id,
                event="reused an identical ready map pack",
                finished=True,
            )

    def complete_job(
        self,
        job_id: str,
        *,
        worker_id: str,
        map_id: str,
        built_archive: Path,
        published_archive: Path,
        artifacts: list[ArtifactRecord] | None = None,
        artifact_metrics: dict[str, Any] | None = None,
        build_cache_key: str | None = None,
        build_cache_aliases: list[str] | None = None,
        build_identity_derivation: dict[str, Any] | None = None,
        build_compatibility_key: str | None = None,
        reuse_strategy: str | None = None,
        reuse_source_job_id: str | None = None,
    ) -> MapJob:
        with self._legacy_pack_lock(published_archive):
            with self._queue_lock():
                job = self.get(job_id)
                if job.status == JobStatus.CANCELLED:
                    raise RuntimeError("job was cancelled")
                self._require_live_claim(job, worker_id)
                published_archive.parent.mkdir(parents=True, exist_ok=True)
                if built_archive != published_archive:
                    built_archive.replace(published_archive)
                final_artifact_keys = {
                    artifact.object_key for artifact in (artifacts or [])
                }
                obsolete_pending = set(job.pending_artifact_keys) - final_artifact_keys
                artifact_gc_keys = sorted(
                    (set(job.artifact_gc_keys) | obsolete_pending) - final_artifact_keys
                )
                return self._update_status_unlocked(
                    job_id,
                    JobStatus.READY,
                    map_id=map_id,
                    pack_path=str(published_archive),
                    pack_bytes=published_archive.stat().st_size,
                    artifacts=artifacts,
                    artifact_metrics=artifact_metrics,
                    build_cache_key=build_cache_key,
                    build_cache_aliases=build_cache_aliases,
                    build_identity_derivation=build_identity_derivation,
                    build_compatibility_key=build_compatibility_key,
                    reuse_strategy=reuse_strategy,
                    reuse_source_job_id=reuse_source_job_id,
                    pending_artifact_keys=[],
                    artifact_gc_keys=artifact_gc_keys,
                    worker_id=worker_id,
                    event=(
                        "map pack ready from compatible parent blocks"
                        if reuse_strategy == "subset"
                        else "map pack ready"
                    ),
                    finished=True,
                )

    def delete_expired_legacy_pack(self, pack_path: Path) -> bool:
        with self._legacy_pack_lock(pack_path):
            with self._queue_lock():
                if any(
                    job.pack_path == str(pack_path)
                    and job.status != JobStatus.EXPIRED
                    for job in self._list_for_destructive_cleanup()
                ):
                    return False
            try:
                if not pack_path.exists():
                    return False
                pack_path.unlink()
            except FileNotFoundError:
                return False
            try:
                pack_path.parent.rmdir()
            except OSError:
                pass
            return True

    def cancel_if_active(self, job_id: str) -> MapJob:
        terminal_statuses = {
            JobStatus.READY,
            JobStatus.FAILED,
            JobStatus.EXPIRED,
            JobStatus.CANCELLED,
        }
        with self._queue_lock():
            job = self.get(job_id)
            if job.status in terminal_statuses:
                return job
            return self._update_status_unlocked(
                job_id,
                JobStatus.CANCELLED,
                event="cancelled by request",
                finished=True,
            )

    def update_user_label(self, job_id: str, user_label: str) -> MapJob:
        with self._queue_lock():
            job = self.get(job_id)
            job.user_label = user_label
            job.updated_at = utc_now_iso()
            self.save(job)
            return job

    def record_download(
        self,
        job_id: str,
        receipt: MapDownloadReceipt,
    ) -> MapJob:
        with self._queue_lock():
            job = self.get(job_id)
            if any(
                existing.receipt_id == receipt.receipt_id
                for existing in job.download_receipts
            ):
                return job
            job.download_receipts.append(receipt)
            job.download_receipts.sort(key=lambda value: value.downloaded_at)
            job.updated_at = utc_now_iso()
            self.save(job)
            return job

    def heartbeat_unless_cancelled(self, job_id: str, *, worker_id: str) -> MapJob:
        with self._queue_lock():
            job = self.get(job_id)
            if job.status == JobStatus.CANCELLED:
                raise RuntimeError("job was cancelled")
            self._require_live_claim(job, worker_id)
            job.updated_at = utc_now_iso()
            self.save(job)
            return job

    @contextmanager
    def keep_worker_lease_alive(
        self,
        job_id: str,
        *,
        worker_id: str,
        interval_seconds: float = 30.0,
        on_heartbeat=None,
    ):
        if interval_seconds <= 0:
            raise ValueError("heartbeat interval must be positive")
        stop = threading.Event()

        def heartbeat_loop() -> None:
            # Refresh the lease before the long-running phase starts.  Waiting
            # for the first interval leaves a narrow window in which a worker
            # can be reclaimed even though it has already entered the guarded
            # phase (especially with short test or development leases).
            try:
                self.heartbeat_unless_cancelled(job_id, worker_id=worker_id)
                if on_heartbeat is not None:
                    on_heartbeat()
            except (KeyError, RuntimeError):
                return
            while not stop.wait(interval_seconds):
                try:
                    self.heartbeat_unless_cancelled(job_id, worker_id=worker_id)
                    if on_heartbeat is not None:
                        on_heartbeat()
                except (KeyError, RuntimeError):
                    return

        thread = threading.Thread(target=heartbeat_loop, name=f"map-job-heartbeat-{job_id}", daemon=True)
        thread.start()
        try:
            yield
        finally:
            stop.set()
            thread.join(timeout=max(interval_seconds, 1.0))

    def claim(self, job_id: str, worker_id: str) -> MapJob:
        with self._queue_lock():
            job = self.get(job_id)
            if job.status != JobStatus.QUEUED:
                raise JobClaimError(f"job is {job.status.value}, not queued")
            if not self._can_start_unlocked(job):
                raise JobClaimError("running admission capacity is exhausted")
            return self._claim_unlocked(job, worker_id)

    def claim_next(
        self,
        worker_id: str,
        *,
        interrupted_job_stale_seconds: float | None = None,
        preferred_job_id: str | None = None,
        resumable_job_ids: Iterable[str] | None = None,
    ) -> MapJob | None:
        with self._queue_lock():
            jobs = (
                self._admission_jobs_unlocked()
                if self.admission_policy is not None
                else self.list()
            )
            allowed_resumable_ids = (
                None
                if resumable_job_ids is None
                else frozenset(str(value) for value in resumable_job_ids)
            )
            # Merge initial admission and yielded parents by their durable
            # waiting timestamp. A completed quantum refreshes updated_at, so
            # an older never-started job runs next; admitting it in turn leaves
            # an older yielded parent next. This gives both classes a bounded
            # turn under sustained arrivals without adding volatile state.
            never_started = sorted(
                (
                    job
                    for job in jobs
                    if job.status == JobStatus.QUEUED
                    and not job.scheduler_yielded
                    and job.attempts == 0
                ),
                key=lambda job: (job.created_at, job.job_id),
            )
            resumable = [
                job
                for job in jobs
                if job.scheduler_yielded and job.worker_id is None
                and (
                    allowed_resumable_ids is None
                    or job.job_id in allowed_resumable_ids
                )
            ]
            if preferred_job_id is not None:
                resumable.sort(
                    key=lambda job: (
                        job.job_id != preferred_job_id,
                        job.updated_at,
                        job.job_id,
                    )
                )
            else:
                resumable.sort(key=lambda job: (job.updated_at, job.job_id))
            queued_retries = sorted(
                (
                    job
                    for job in jobs
                    if job.status == JobStatus.QUEUED
                    and not job.scheduler_yielded
                    and job.attempts > 0
                ),
                key=lambda job: (job.updated_at, job.job_id),
            )
            initial_and_resumable: list[MapJob] = []
            while never_started or resumable:
                if not never_started:
                    initial_and_resumable.append(resumable.pop(0))
                    continue
                if not resumable:
                    initial_and_resumable.append(never_started.pop(0))
                    continue
                never_started_key = (
                    never_started[0].created_at,
                    never_started[0].job_id,
                )
                resumable_key = (
                    resumable[0].updated_at,
                    resumable[0].job_id,
                )
                if never_started_key <= resumable_key:
                    initial_and_resumable.append(never_started.pop(0))
                else:
                    initial_and_resumable.append(resumable.pop(0))
            for job in (*initial_and_resumable, *queued_retries):
                if not self._can_start_unlocked(job, jobs=jobs):
                    continue
                if job.scheduler_yielded:
                    return self._resume_yielded_unlocked(job, worker_id)
                claimed = self._claim_unlocked(job, worker_id)
                if claimed.status == JobStatus.VALIDATING:
                    return claimed
            if interrupted_job_stale_seconds is None:
                return None
            for job in jobs:
                if not self._is_interrupted(job, worker_id, interrupted_job_stale_seconds):
                    continue
                if not self._can_start_unlocked(job, jobs=jobs):
                    continue
                job.status = JobStatus.QUEUED
                job.updated_at = utc_now_iso()
                job.finished_at = None
                job.progress_completed = None
                job.progress_total = None
                job.progress_phase = None
                job.progress_unit = None
                job.progress_completed_units = None
                job.progress_total_units = None
                job.progress_indeterminate = None
                job.events.append(
                    {
                        "at": job.updated_at,
                        "status": JobStatus.QUEUED.value,
                        "message": "requeued after worker restart",
                    }
                )
                claimed = self._claim_unlocked(job, worker_id)
                if claimed.status == JobStatus.VALIDATING:
                    return claimed
            return None

    def queue_position(self, job_id: str) -> int | None:
        """Estimate a one-based position among durable waiting jobs.

        A yielded parent can be temporarily ineligible for worker resources,
        so the next actual claim may skip ahead of this waiting order.
        """
        with self._queue_lock():
            jobs = self._admission_jobs_unlocked()
            waiting = [job for job in jobs if is_waiting(job)]
            # Initial requests and yielded chunked jobs take turns by their
            # durable wait timestamp; retries follow those two classes.
            first_pass = sorted(
                (job for job in waiting if job.scheduler_yielded or job.attempts == 0),
                key=lambda job: (
                    job.updated_at if job.scheduler_yielded else job.created_at,
                    job.job_id,
                ),
            )
            retries = sorted(
                (job for job in waiting if not job.scheduler_yielded and job.attempts > 0),
                key=lambda job: (job.updated_at, job.job_id),
            )
            for position, job in enumerate((*first_pass, *retries), start=1):
                if job.job_id == job_id:
                    return position
            return None

    def yield_chunked_job(self, job_id: str, *, worker_id: str) -> MapJob:
        """Release one active public parent without consuming a retry."""

        with self._queue_lock():
            job = self.get(job_id)
            self._require_live_claim(job, worker_id)
            if job.status in {
                JobStatus.QUEUED,
                JobStatus.READY,
                JobStatus.FAILED,
                JobStatus.CANCELLED,
                JobStatus.EXPIRED,
            }:
                raise RuntimeError("job is not yieldable")
            job.scheduler_yielded = True
            job.worker_id = None
            job.updated_at = utc_now_iso()
            self.save(job)
            return job

    def _resume_yielded_unlocked(self, job: MapJob, worker_id: str) -> MapJob:
        if not job.scheduler_yielded or job.worker_id is not None:
            raise JobClaimError("job is not available for scheduler resume")
        if not self._can_start_unlocked(job):
            raise JobClaimError("running admission capacity is exhausted")
        job.scheduler_yielded = False
        job.worker_id = worker_id
        job.updated_at = utc_now_iso()
        self.save(job)
        return job

    def _claim_unlocked(self, job: MapJob, worker_id: str) -> MapJob:
        if job.attempts >= job.max_attempts:
            return self._update_status_unlocked(
                job.job_id,
                JobStatus.FAILED,
                error="maximum retry attempts exceeded",
                error_code="map_build_failed",
                finished=True,
            )
        job.status = JobStatus.VALIDATING
        job.scheduler_yielded = False
        job.updated_at = utc_now_iso()
        job.started_at = job.started_at or job.updated_at
        job.worker_id = worker_id
        job.attempts += 1
        job.error = None
        job.error_code = None
        job.progress_completed = None
        job.progress_total = None
        job.progress_phase = None
        job.progress_unit = None
        job.progress_completed_units = None
        job.progress_total_units = None
        job.progress_indeterminate = None
        job.events.append(
            {
                "at": job.updated_at,
                "status": job.status.value,
                "message": f"claimed by worker {worker_id}",
            }
        )
        self.save(job)
        return job

    def _admission_jobs_unlocked(
        self,
        *,
        installation_id: str | None = None,
    ) -> list[MapJob]:
        """Load only durable records that can affect this admission decision."""
        jobs: dict[str, MapJob] = {}
        failures: list[Exception] = []
        for path in sorted(self.active_index_root.glob("*.idx")):
            try:
                job = self.get(path.stem)
            except Exception as exc:
                failures.append(exc)
                continue
            if job.status in ACTIVE_STATUSES:
                jobs[job.job_id] = job
        if installation_id:
            index_root = self._installation_index_path(installation_id)
            for path in sorted(index_root.glob("*.idx")):
                try:
                    entry = json.loads(path.read_text())
                    if entry.get("clientInstallationId") != installation_id:
                        raise ValueError("installation admission index is inconsistent")
                    job = self.get(str(entry["jobId"]))
                    if job.client_installation_id != installation_id:
                        raise ValueError("installation admission owner is inconsistent")
                except Exception as exc:
                    failures.append(exc)
                    continue
                jobs[job.job_id] = job
        if failures:
            raise AdmissionCapacityError(
                "durable map admission state is unavailable",
                code="admission_state_unavailable",
            )
        return list(jobs.values())

    def _can_start_unlocked(
        self,
        job: MapJob,
        *,
        jobs: list[MapJob] | None = None,
    ) -> bool:
        if self.admission_policy is None:
            return True
        return self.admission_policy.can_start(
            job,
            jobs if jobs is not None else self._admission_jobs_unlocked(),
        )

    def requeue_retryable_failures(
        self,
        *,
        non_retryable_error_codes: Iterable[str] = (),
    ) -> int:
        non_retryable = frozenset(str(value) for value in non_retryable_error_codes)
        count = 0
        with self._queue_lock():
            for job in self.list():
                if (
                    job.status == JobStatus.FAILED
                    and job.attempts < job.max_attempts
                    and job.error_code not in non_retryable
                ):
                    if self.admission_policy is not None:
                        try:
                            self.admission_policy.validate_create(job, self._admission_jobs_unlocked())
                        except AdmissionCapacityError as exc:
                            if exc.status_code != 429:
                                raise
                            continue
                    job.status = JobStatus.QUEUED
                    job.updated_at = utc_now_iso()
                    job.finished_at = None
                    job.progress_completed = None
                    job.progress_total = None
                    job.progress_phase = None
                    job.progress_unit = None
                    job.progress_completed_units = None
                    job.progress_total_units = None
                    job.progress_indeterminate = None
                    job.events.append({"at": job.updated_at, "status": job.status.value, "message": "requeued for retry"})
                    self.save(job)
                    count += 1
        return count

    def _is_interrupted(self, job: MapJob, worker_id: str, stale_after_seconds: float) -> bool:
        active_statuses = {
            JobStatus.VALIDATING,
            JobStatus.RESOLVING_SOURCE,
            JobStatus.EXTRACTING_PBF,
            JobStatus.CONVERTING_FEATURES,
            JobStatus.PACKAGING,
        }
        return (
            job.status in active_statuses
            and bool(job.worker_id)
            and job.worker_id != worker_id
            and _age_seconds(job.updated_at) >= stale_after_seconds
        )

    def _path(self, job_id: str) -> Path:
        if not re.match(r"^[a-zA-Z0-9_-]+$", job_id):
            raise ValueError("invalid job id")
        return self.root / f"{job_id}.json"

    @contextmanager
    def _queue_lock(self):
        local_key = str(self.lock_path.resolve())
        held = getattr(self._held_queue_locks, "paths", None)
        if held is None:
            held = self._held_queue_locks.paths = set()
        if local_key in held:
            yield
            return
        with self._local_queue_locks_guard:
            local_lock = self._local_queue_locks.setdefault(
                local_key,
                threading.Lock(),
            )
        with local_lock:
            descriptor = os.open(self.lock_path, os.O_CREAT | os.O_RDWR, 0o600)
            try:
                fcntl.flock(descriptor, fcntl.LOCK_EX)
                held.add(local_key)
                self._recover_pending_writes()
                yield
            finally:
                held.discard(local_key)
                fcntl.flock(descriptor, fcntl.LOCK_UN)
                os.close(descriptor)

    @contextmanager
    def _artifact_key_lock(self, object_key: str):
        digest = hashlib.sha256(object_key.encode("utf-8")).hexdigest()
        lock_path = self.artifact_lock_root / f"{digest[:2]}.lock"
        local_key = str(lock_path.resolve())
        with self._local_artifact_locks_guard:
            local_lock = self._local_artifact_locks.setdefault(
                local_key,
                threading.Lock(),
            )
        with local_lock:
            descriptor = os.open(lock_path, os.O_CREAT | os.O_RDWR, 0o600)
            try:
                fcntl.flock(descriptor, fcntl.LOCK_EX)
                yield
            finally:
                fcntl.flock(descriptor, fcntl.LOCK_UN)
                os.close(descriptor)

    def _legacy_pack_lock(self, pack_path: Path):
        return self._artifact_key_lock(
            f"legacy-pack:{pack_path.resolve(strict=False)}"
        )


class MapJobService:
    def __init__(
        self,
        source_index: SourceIndex,
        store: JobStore,
        limits: JobLimits | None = None,
        *,
        repo_root: Path | None = None,
        label_target2_enabled: bool = False,
        building_target3_enabled: bool = False,
        building_target3_allowlist: frozenset[str] = frozenset(),
        poi_target5_enabled: bool = False,
        poi_target5_allowlist: frozenset[str] = frozenset(),
        poi_contours_allowlist: frozenset[str] = frozenset(),
        generation_profile_policy: GenerationProfilePolicy | None = None,
        deployment_channel: str = "production",
        estimate_coordinator=None,
        building_task_store=None,
    ):
        self.repo_root = repo_root
        self.source_index = source_index
        self.store = store
        self.limits = limits or JobLimits()
        self.label_target2_enabled = label_target2_enabled
        self.building_target3_enabled = building_target3_enabled
        self.building_target3_allowlist = building_target3_allowlist
        self.poi_target5_enabled = poi_target5_enabled
        self.poi_target5_allowlist = poi_target5_allowlist
        self.poi_contours_allowlist = poi_contours_allowlist
        self.generation_profile_policy = generation_profile_policy
        self.deployment_channel = deployment_channel
        self.estimate_coordinator = estimate_coordinator
        self.building_task_store = building_task_store

    def supported_renderer_format_versions(
        self,
        client_installation_id: str | None,
    ) -> list[int]:
        if self.generation_profile_policy is not None:
            canary_profiles: set[str] = set()
            if client_installation_id in self.building_target3_allowlist:
                canary_profiles.add(
                    self.generation_profile_policy.profile_id_for_renderer_format(3)
                )
            if (client_installation_id in self.poi_target5_allowlist
                    and "map-pois-v1" in self.generation_profile_policy.profiles_by_id):
                canary_profiles.add(
                    self.generation_profile_policy.profile_id_for_renderer_format(5)
                )
            return [
                profile.renderer_format_version
                for profile in self.generation_profile_policy.available_profiles(
                    self.deployment_channel,
                    canary_profile_ids=frozenset(canary_profiles),
                )
            ]
        supported = [1]
        if self.label_target2_enabled:
            supported.insert(0, 2)
        if (
            self.building_target3_enabled and not self.building_target3_allowlist
        ) or client_installation_id in self.building_target3_allowlist:
            supported.insert(0, 3)
        if (
            self.poi_target5_enabled and not self.poi_target5_allowlist
        ) or client_installation_id in self.poi_target5_allowlist:
            supported.insert(0, 5)
        return supported

    def generation_capabilities(
        self,
        client_installation_id: str,
    ) -> dict[str, Any]:
        if self.generation_profile_policy is None:
            raise RuntimeError("generation profile policy is not configured")
        canary_profiles: set[str] = set()
        if client_installation_id in self.building_target3_allowlist:
            canary_profiles.add(
                self.generation_profile_policy.profile_id_for_renderer_format(3)
            )
        if (client_installation_id in self.poi_target5_allowlist
                and "map-pois-v1" in self.generation_profile_policy.profiles_by_id):
            canary_profiles.add(
                self.generation_profile_policy.profile_id_for_renderer_format(5)
            )
        profiles = self.generation_profile_policy.available_profiles(
            self.deployment_channel,
            canary_profile_ids=frozenset(canary_profiles),
        )
        public_profiles = []
        for profile in profiles:
            value = profile.public_dict()
            if profile.renderer_format_version == 5:
                value["optionalFeatures"] = list(self._poi_optional_features(client_installation_id))
            public_profiles.append(value)
        return {
            "schemaVersion": 1,
            "deploymentChannel": self.deployment_channel,
            "policySha256": self.generation_profile_policy.sha256,
            "generationProfiles": public_profiles,
            "supportsFineHillshade": any(p.renderer_format_version == 4 for p in profiles),
        }

    def _poi_optional_features(self, installation: str | None) -> tuple[str, ...]:
        if self.generation_profile_policy is None:
            return ()
        return self.generation_profile_policy.available_optional_features(
            self.deployment_channel, canary=installation in self.poi_contours_allowlist,
        )

    def create_job(
        self,
        request: dict[str, Any],
        *,
        admission_partition: str = "public",
    ) -> MapJob:
        if admission_partition not in {"public", "operator"}:
            raise ValueError("admission partition is invalid")
        client_installation_id, client_request_id, existing = self.resolve_client_request(
            request
        )
        install_on_device = request.get("installOnDevice", False)
        if not isinstance(install_on_device, bool):
            raise ValueError("installOnDevice must be a boolean")
        if existing is not None:
            return existing
        try:
            geometry = normalize_geometry(request)
            self.limits.validate_geometry(geometry)
            required_bounds = source_selection_bounds(geometry, request, repo_root=self.repo_root)
            source = self.source_index.resolve_for_bounds(required_bounds)
        except (GeometryError, LimitError, SourceResolutionError) as exc:
            raise ValueError(str(exc)) from exc
        job = MapJob(
            job_id=self._new_job_id(),
            status=JobStatus.QUEUED,
            request=dict(request),
            geometry=geometry,
            source_region=source,
            client_installation_id=client_installation_id,
            client_request_id=client_request_id,
            install_on_device=install_on_device,
        )
        if self.store.admission_policy is not None:
            job.admission_partition = admission_partition
        with self.store.lock_job_creation():
            if client_installation_id and client_request_id:
                existing = self.store.get_by_client_request(
                    client_installation_id,
                    client_request_id,
                )
                if existing is not None:
                    if (
                        existing.request != job.request
                        and not _is_compatible_renderer_fallback_replay(
                            job.request,
                            existing.request,
                        )
                    ):
                        raise ValueError(
                            "clientRequestId was already used for a different map request"
                        )
                    return existing
            if self.store.admission_policy is not None:
                jobs = self.store._admission_jobs_unlocked()
                self.store.admission_policy.validate_create(job, jobs)
                active_jobs = [existing_job for existing_job in jobs if existing_job.status in ACTIVE_STATUSES]
            else:
                active_jobs = self.store.list_active()
            if self.store.admission_policy is None:
                self.limits.validate_active_jobs(active_jobs)
            if self.estimate_coordinator is not None:
                try:
                    self.estimate_coordinator.prepare_initial(job, active_jobs)
                except Exception:
                    # ETA state is advisory and must never reject a valid map.
                    job.preparation_estimate = None
                    job.preparation_estimator_context = None
            self.store.save(job)
        if self.estimate_coordinator is not None:
            try:
                self.estimate_coordinator.record_prepared(job)
            except Exception:
                pass
        return job

    @contextmanager
    def lock_client_request(
        self,
        client_installation_id: str | None,
        client_request_id: str | None,
    ):
        if client_installation_id is None or client_request_id is None:
            yield
            return
        with self.store.lock_client_request(
            client_installation_id,
            client_request_id,
        ):
            yield

    def resolve_client_request(
        self,
        request: dict[str, Any],
    ) -> tuple[str | None, str | None, MapJob | None]:
        """Validate idempotency fields and return an existing matching request."""
        _validate_map_job_fields(request)
        from .map_labels import renderer_format_version

        client_installation_id = _client_identifier(request, "clientInstallationId")
        client_request_id = _client_identifier(request, "clientRequestId")
        if bool(client_installation_id) != bool(client_request_id):
            raise ValueError(
                "clientInstallationId and clientRequestId must be provided together"
            )
        existing = None
        if client_installation_id and client_request_id:
            existing = self.find_by_client_request(
                client_installation_id,
                client_request_id,
            )
            if existing is not None and (
                existing.request == request
                or _is_compatible_renderer_fallback_replay(
                    request,
                    existing.request,
                )
            ):
                # Generation gates govern new work. Exact replays keep
                # returning jobs created under earlier gate states. A target-3
                # retry also recovers a stored target-2/1 compatibility fallback
                # after its response was lost, even if target 3 is now enabled.
                return client_installation_id, client_request_id, existing

        requested_format = renderer_format_version(request)
        supported_formats = self.supported_renderer_format_versions(
            client_installation_id
        )
        if requested_format not in supported_formats:
            raise UnsupportedRendererTargetError(
                requested_format,
                supported_formats,
            )
        if requested_format == 5:
            from .map_pois import POI_REQUIRED_FEATURES, requested_poi_features
            requested = requested_poi_features(request)
            available = POI_REQUIRED_FEATURES + self._poi_optional_features(client_installation_id)
            if not set(requested).issubset(available):
                raise UnsupportedRendererFeaturesError(supported_formats, requested, tuple(sorted(available)))
        if not client_installation_id or not client_request_id:
            return client_installation_id, client_request_id, None
        if existing is not None:
            raise ValueError(
                "clientRequestId was already used for a different map request"
            )
        return client_installation_id, client_request_id, None

    def get_job(self, job_id: str) -> MapJob:
        return self.store.get(job_id)

    def get_job_for_installation(
        self,
        job_id: str,
        client_installation_id: str | None,
    ) -> MapJob:
        job = self.get_job(job_id)
        if job.client_installation_id is None:
            if client_installation_id is None:
                return job
            raise KeyError(job_id)
        if client_installation_id is None:
            raise KeyError(job_id)
        normalized = _validate_identifier(client_installation_id, "clientInstallationId")
        if job.client_installation_id != normalized:
            raise KeyError(job_id)
        return job

    def list_jobs(self, *, client_installation_id: str | None = None) -> list[MapJob]:
        if client_installation_id is None:
            return self.store.list()
        normalized = _validate_identifier(client_installation_id, "clientInstallationId")
        return self.store.list_for_installation(normalized)

    def find_by_client_request(self, client_installation_id: str, client_request_id: str) -> MapJob | None:
        return self.store.get_by_client_request(
            client_installation_id,
            client_request_id,
        )

    def find_by_map_id(
        self,
        map_id: str,
        *,
        client_installation_id: str | None = None,
        allow_owned_without_installation: bool = False,
    ) -> MapJob | None:
        normalized = (
            _validate_identifier(client_installation_id, "clientInstallationId")
            if client_installation_id is not None
            else None
        )
        candidates = [
            job
            for job in self.store.list_for_map_id(map_id)
            if job.map_id == map_id and job.status == JobStatus.READY
        ]
        if normalized is not None:
            candidates = [
                job
                for job in candidates
                if job.client_installation_id == normalized
            ]
        elif not allow_owned_without_installation:
            candidates = [job for job in candidates if job.client_installation_id is None]
        if not candidates:
            return None
        return max(candidates, key=lambda job: job.created_at)

    def cancel_job(self, job_id: str) -> MapJob:
        job = self.store.cancel_if_active(job_id)
        if job.status == JobStatus.CANCELLED and self.building_task_store is not None:
            try:
                # Fence leased/pending child tasks immediately.  The worker's
                # cancellation check remains the normal path, but an API
                # cancellation can race a long read-only scan and otherwise
                # leave its resource reservation active until lease expiry.
                self.building_task_store.cancel_plan(job_id)
            except Exception:
                # Cancellation of the public job must remain idempotent even
                # if the optional coordinator store is temporarily unavailable.
                pass
        return job

    def update_user_label_for_installation(
        self,
        job_id: str,
        client_installation_id: str,
        display_name: Any,
    ) -> MapJob:
        job = self.get_job_for_installation(job_id, client_installation_id)
        if job.client_installation_id is None:
            raise ValueError("legacy unowned jobs cannot store user labels")
        return self.store.update_user_label(job_id, _normalize_user_label(display_name))

    def record_download_for_installation(
        self,
        job_id: str,
        client_installation_id: str,
        payload: dict[str, Any],
    ) -> MapJob:
        job = self.get_job_for_installation(job_id, client_installation_id)
        if job.client_installation_id is None:
            raise ValueError("legacy unowned jobs cannot store download receipts")
        # A receipt the server already accepted stays accepted after the job
        # expires: replaying it is an idempotent success, so a client that
        # lost the acknowledgment can settle it instead of retrying forever.
        replayed_receipt_id = payload.get("receiptId")
        if isinstance(replayed_receipt_id, str) and any(
            existing.receipt_id == replayed_receipt_id
            for existing in job.download_receipts
        ):
            return job
        if job.status != JobStatus.READY:
            raise MapJobNotReadyForReceiptError(job.status.value)
        required_fields = {"receiptId", "artifactFormat", "bytes"}
        if not required_fields.issubset(payload) or not set(payload).issubset(
            required_fields | {"sha256"}
        ):
            raise ValueError("download receipt has invalid fields")
        receipt_id = payload.get("receiptId")
        artifact_format = payload.get("artifactFormat")
        sha256 = payload.get("sha256")
        byte_count = payload.get("bytes")
        if not isinstance(receipt_id, str) or not _DOWNLOAD_RECEIPT_ID_RE.fullmatch(receipt_id):
            raise ValueError("receiptId is invalid")
        if not isinstance(artifact_format, str) or not _ARTIFACT_FORMAT_RE.fullmatch(artifact_format):
            raise ValueError("artifactFormat is invalid")
        if sha256 is not None and (
            not isinstance(sha256, str) or not _SHA256_RE.fullmatch(sha256)
        ):
            raise ValueError("sha256 is invalid")
        if isinstance(byte_count, bool) or not isinstance(byte_count, int) or byte_count <= 0:
            raise ValueError("bytes must be a positive integer")

        artifact = next(
            (value for value in job.artifacts if value.format == artifact_format),
            None,
        )
        if artifact is not None:
            if sha256 != artifact.sha256 or byte_count != artifact.bytes:
                raise ValueError("download receipt does not match the ready artifact")
        elif artifact_format == "zip-stored-v1" and job.pack_path:
            if job.pack_bytes is not None and byte_count != job.pack_bytes:
                raise ValueError("download receipt does not match the ready pack")
        else:
            raise ValueError("download receipt references an unknown artifact")

        return self.store.record_download(
            job_id,
            MapDownloadReceipt(
                receipt_id=receipt_id,
                artifact_format=artifact_format,
                bytes=byte_count,
                sha256=sha256,
                downloaded_at=utc_now_iso(),
            ),
        )

    def _new_job_id(self) -> str:
        return uuid.uuid4().hex[:20]


class JobClaimError(RuntimeError):
    pass


_CLIENT_IDENTIFIER_RE = re.compile(r"^[A-Za-z0-9_-]{8,128}$")
_DOWNLOAD_RECEIPT_ID_RE = re.compile(r"^[A-Za-z0-9._:-]{8,160}$")
_ARTIFACT_FORMAT_RE = re.compile(r"^[a-z0-9][a-z0-9._-]{2,63}$")
_SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
_MAP_JOB_REQUEST_FIELDS = {
    "mode",
    "bbox",
    "geometry",
    "route",
    "corridorWidthM",
    "displayName",
    "clientInstallationId",
    "clientRequestId",
    "installOnDevice",
    "target",
    "labels",
}


def _client_identifier(request: dict[str, Any], key: str) -> str | None:
    value = request.get(key)
    if value is None:
        return None
    if not isinstance(value, str):
        raise ValueError(f"{key} must be a string")
    return _validate_identifier(value, key)


def _validate_map_job_fields(request: dict[str, Any]) -> None:
    from .map_buildings import BUILDING_RENDERER_FORMAT_VERSION
    from .map_labels import (
        LABEL_PROFILE_VERSION,
        LABEL_RENDERER_FORMAT_VERSION,
        MAX_PREFERRED_LANGUAGES,
        normalize_language_tag,
    )
    from .map_pois import POI_RENDERER_FORMAT_VERSION
    from .topography_artifacts import TOPOGRAPHY_RENDERER_FORMAT_VERSION

    unexpected = sorted(set(request) - _MAP_JOB_REQUEST_FIELDS)
    if unexpected:
        raise ValueError(f"map request has invalid fields: {', '.join(unexpected)}")
    if "displayName" in request:
        request["displayName"] = _normalize_user_label(request["displayName"])
    if "target" in request:
        target = request["target"]
        if not isinstance(target, dict):
            raise ValueError("target must be an object")
        unexpected_target = sorted(
            set(target) - {"renderer", "rendererFormatVersion", "firmwareVersion", "requestedFeatures", "terrainProfileVersion"}
        )
        if unexpected_target:
            raise ValueError(
                f"target has invalid fields: {', '.join(unexpected_target)}"
            )
        normalized_target: dict[str, Any] = {}
        if "renderer" in target:
            if target["renderer"] != "esp32-fmb":
                raise ValueError("target renderer must be esp32-fmb")
            normalized_target["renderer"] = "esp32-fmb"
        if "rendererFormatVersion" in target:
            renderer_format_version = target["rendererFormatVersion"]
            if (
                type(renderer_format_version) is not int
                or renderer_format_version not in {
                    1,
                    LABEL_RENDERER_FORMAT_VERSION,
                    BUILDING_RENDERER_FORMAT_VERSION,
                    POI_RENDERER_FORMAT_VERSION,
                    TOPOGRAPHY_RENDERER_FORMAT_VERSION,
                }
            ):
                raise ValueError("target rendererFormatVersion must be 1, 2, 3, 4, or 5")
            normalized_target["rendererFormatVersion"] = renderer_format_version
        if "terrainProfileVersion" in target:
            if target.get("rendererFormatVersion") != 4 or type(target["terrainProfileVersion"]) is not int or target["terrainProfileVersion"] not in (1, 2):
                raise ValueError("terrain requires target 4 and profile 1")
            normalized_target["terrainProfileVersion"] = target["terrainProfileVersion"]
        if "firmwareVersion" in target:
            firmware_version = target["firmwareVersion"]
            if not isinstance(firmware_version, str):
                raise ValueError("target firmwareVersion must be a string")
            firmware_version = firmware_version.strip()
            if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._+-]{0,63}", firmware_version):
                raise ValueError("target firmwareVersion is invalid")
            normalized_target["firmwareVersion"] = firmware_version
        if normalized_target.get("rendererFormatVersion") == POI_RENDERER_FORMAT_VERSION:
            from .map_pois import requested_poi_features
            normalized_target["requestedFeatures"] = list(requested_poi_features(request))
        elif "requestedFeatures" in target:
            raise ValueError("requestedFeatures requires renderer target 5")
        request["target"] = normalized_target
    renderer_format_version = request.get("target", {}).get("rendererFormatVersion", 1)
    if renderer_format_version in {
        LABEL_RENDERER_FORMAT_VERSION,
        BUILDING_RENDERER_FORMAT_VERSION,
        POI_RENDERER_FORMAT_VERSION,
        TOPOGRAPHY_RENDERER_FORMAT_VERSION,
    } and request.get("target", {}).get("renderer") != "esp32-fmb":
        raise ValueError(
            f"renderer format {renderer_format_version} requires explicit esp32-fmb target"
        )
    if "labels" in request:
        labels = request["labels"]
        if not isinstance(labels, dict):
            raise ValueError("labels must be an object")
        unexpected_labels = sorted(
            set(labels) - {"profileVersion", "preferredLanguages", "internationalFallback"}
        )
        if unexpected_labels:
            raise ValueError(
                f"labels has invalid fields: {', '.join(unexpected_labels)}"
            )
        if labels.get("profileVersion") != LABEL_PROFILE_VERSION:
            raise ValueError("labels profileVersion must be 1")
        preferred = labels.get("preferredLanguages")
        if not isinstance(preferred, list):
            raise ValueError("labels preferredLanguages must be an array")
        normalized_languages: list[str] = []
        for value in preferred:
            language = normalize_language_tag(value)
            if language not in normalized_languages:
                normalized_languages.append(language)
        if len(normalized_languages) > MAX_PREFERRED_LANGUAGES:
            raise ValueError("labels preferredLanguages supports at most three tags")
        fallback = normalize_language_tag(labels.get("internationalFallback"))
        request["labels"] = {
            "profileVersion": LABEL_PROFILE_VERSION,
            "preferredLanguages": normalized_languages,
            "internationalFallback": fallback,
        }
    if renderer_format_version in {
        LABEL_RENDERER_FORMAT_VERSION,
        BUILDING_RENDERER_FORMAT_VERSION,
        POI_RENDERER_FORMAT_VERSION,
        TOPOGRAPHY_RENDERER_FORMAT_VERSION,
    }:
        if "labels" not in request:
            raise ValueError(
                f"renderer format {renderer_format_version} requires labels"
            )
    elif "labels" in request:
        raise ValueError("labels require renderer format 2, 3, or 4")


def _validate_identifier(value: str, key: str) -> str:
    if not _CLIENT_IDENTIFIER_RE.fullmatch(value):
        raise ValueError(f"{key} must contain 8-128 letters, numbers, hyphens, or underscores")
    return value


def _is_compatible_renderer_fallback_replay(
    requested: dict[str, Any],
    existing: dict[str, Any],
) -> bool:
    """Recognize the exact target-3 to target-2/1 rollout fallback pair."""
    requested_target = requested.get("target")
    existing_target = existing.get("target")
    if not isinstance(requested_target, dict) or not isinstance(
        existing_target, dict
    ):
        return False
    if (
        requested_target.get("renderer") != "esp32-fmb"
        or requested_target.get("rendererFormatVersion") != 3
        or existing_target.get("renderer") != "esp32-fmb"
        or existing_target.get("rendererFormatVersion") not in {1, 2}
    ):
        return False

    expected = dict(requested)
    expected_target = dict(requested_target)
    fallback_format = existing_target["rendererFormatVersion"]
    expected_target["rendererFormatVersion"] = fallback_format
    expected["target"] = expected_target
    if fallback_format == 1:
        expected.pop("labels", None)
    return expected == existing


def _normalize_user_label(value: Any) -> str:
    if not isinstance(value, str):
        raise ValueError("displayName must be a string")
    label = value.strip()
    if not label:
        raise ValueError("displayName must not be empty")
    if len(label) > 80:
        raise ValueError("displayName must be at most 80 characters")
    if len(label.encode("utf-8")) > 240:
        raise ValueError("displayName must be at most 240 UTF-8 bytes")
    if any(
        ord(character) < 32 or 127 <= ord(character) <= 159
        for character in label
    ):
        raise ValueError("displayName must not contain control characters")
    return label


def _age_seconds(value: str) -> float:
    try:
        parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
        if parsed.tzinfo is None:
            parsed = parsed.replace(tzinfo=timezone.utc)
    except (TypeError, ValueError):
        return float("inf")
    return max((datetime.now(timezone.utc) - parsed).total_seconds(), 0)
