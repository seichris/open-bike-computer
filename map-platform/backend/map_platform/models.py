from __future__ import annotations

from dataclasses import dataclass, field
from datetime import datetime, timezone
from enum import Enum
import math
import re
from typing import Any

from .artifacts import ArtifactRecord


class GeometryMode(str, Enum):
    CUSTOM_BBOX = "custom_bbox"
    CUSTOM_POLYGON = "custom_polygon"
    ROUTE_CORRIDOR = "route_corridor"
    CURATED_REGION = "curated_region"


class JobStatus(str, Enum):
    QUEUED = "queued"
    VALIDATING = "validating"
    RESOLVING_SOURCE = "resolving_source"
    EXTRACTING_PBF = "extracting_pbf"
    CONVERTING_FEATURES = "converting_features"
    PACKAGING = "packaging"
    READY = "ready"
    FAILED = "failed"
    EXPIRED = "expired"
    CANCELLED = "cancelled"


def utc_now_iso() -> str:
    return datetime.now(timezone.utc).isoformat(timespec="microseconds").replace("+00:00", "Z")


@dataclass(frozen=True)
class Bounds:
    min_lon: float
    min_lat: float
    max_lon: float
    max_lat: float

    @classmethod
    def from_list(cls, values: list[float] | tuple[float, float, float, float]) -> "Bounds":
        if len(values) != 4:
            raise ValueError("bounds must contain [minLon, minLat, maxLon, maxLat]")
        return cls(float(values[0]), float(values[1]), float(values[2]), float(values[3]))

    def to_list(self) -> list[float]:
        return [self.min_lon, self.min_lat, self.max_lon, self.max_lat]


@dataclass(frozen=True)
class NormalizedGeometry:
    mode: GeometryMode
    bounds: Bounds
    area_km2: float
    vertex_count: int
    geometry: dict[str, Any] | None = None
    route_point_count: int = 0
    corridor_width_m: float | None = None

    def to_dict(self) -> dict[str, Any]:
        data: dict[str, Any] = {
            "mode": self.mode.value,
            "bounds": self.bounds.to_list(),
            "areaKm2": self.area_km2,
            "vertexCount": self.vertex_count,
            "routePointCount": self.route_point_count,
        }
        if self.geometry is not None:
            data["geometry"] = self.geometry
        if self.corridor_width_m is not None:
            data["corridorWidthM"] = self.corridor_width_m
        return data


@dataclass(frozen=True)
class SourceRegion:
    id: str
    provider: str
    name: str
    url: str
    bounds: Bounds
    local_path: str | None = None
    published_at: str | None = None
    checksum: str | None = None
    license: str = "ODbL-1.0"
    preview_geometry: dict[str, Any] | None = None
    parts: tuple["SourceRegion", ...] = ()
    fallback: "SourceRegion | None" = None

    @classmethod
    def from_dict(cls, data: dict[str, Any]) -> "SourceRegion":
        return cls(
            id=str(data["id"]),
            provider=str(data["provider"]),
            name=str(data["name"]),
            url=str(data["url"]),
            bounds=Bounds.from_list(data["bounds"]),
            local_path=data.get("localPath"),
            published_at=data.get("publishedAt"),
            checksum=data.get("checksum"),
            license=str(data.get("license", "ODbL-1.0")),
            preview_geometry=data.get("previewGeometry"),
            parts=tuple(cls.from_dict(part) for part in data.get("parts", ())),
            fallback=cls.from_dict(data["fallback"]) if data.get("fallback") else None,
        )

    def to_dict(self, *, include_internal: bool = False) -> dict[str, Any]:
        result = {
            "id": self.id,
            "provider": self.provider,
            "name": self.name,
            "url": self.url,
            "bounds": self.bounds.to_list(),
            "localPath": self.local_path,
            "publishedAt": self.published_at,
            "checksum": self.checksum,
            "license": self.license,
        }
        if include_internal and self.preview_geometry is not None:
            result["previewGeometry"] = self.preview_geometry
        if include_internal and self.parts:
            result["parts"] = [part.to_dict() for part in self.parts]
            if self.fallback is not None:
                result["fallback"] = self.fallback.to_dict()
        return result


@dataclass(frozen=True)
class MapDownloadReceipt:
    receipt_id: str
    artifact_format: str
    bytes: int
    downloaded_at: str
    sha256: str | None = None

    def to_dict(self) -> dict[str, Any]:
        return {
            "receiptId": self.receipt_id,
            "artifactFormat": self.artifact_format,
            "bytes": self.bytes,
            "sha256": self.sha256,
            "downloadedAt": self.downloaded_at,
        }

    @classmethod
    def from_dict(cls, data: dict[str, Any]) -> "MapDownloadReceipt":
        return cls(
            receipt_id=str(data["receiptId"]),
            artifact_format=str(data["artifactFormat"]),
            bytes=int(data["bytes"]),
            sha256=data.get("sha256"),
            downloaded_at=str(data["downloadedAt"]),
        )


# Artifact-metrics key for the durable map contract the producer signed.
COMPATIBILITY_CONTRACT_METRIC = "compatibilityContract"
# Artifact-metrics key for the reader features the producer derived from the
# signed stream manifest (map_stream.stream_reader_features). Like the
# contract, it lives in the metrics because every control-plane version saves
# them verbatim and exact reuse copies them.
STREAM_READER_FEATURES_METRIC = "streamReaderFeatures"


@dataclass
class MapJob:
    job_id: str
    status: JobStatus
    request: dict[str, Any]
    geometry: NormalizedGeometry
    source_region: SourceRegion
    client_installation_id: str | None = None
    client_request_id: str | None = None
    install_on_device: bool = False
    created_at: str = field(default_factory=utc_now_iso)
    updated_at: str = field(default_factory=utc_now_iso)
    error: str | None = None
    error_code: str | None = None
    map_id: str | None = None
    pack_path: str | None = None
    pack_bytes: int | None = None
    artifacts: list[ArtifactRecord] = field(default_factory=list)
    artifact_metrics: dict[str, Any] | None = None
    user_label: str | None = None
    catalog_publication_id: str | None = None
    catalog_map_entry_id: str | None = None
    catalog_publication_state: str | None = None
    catalog_publication_error: str | None = None
    catalog_publication_attempts: int = 0
    catalog_publication_updated_at: str | None = None
    build_cache_key: str | None = None
    build_cache_aliases: list[str] = field(default_factory=list)
    build_identity_derivation: dict[str, Any] | None = None
    build_compatibility_key: str | None = None
    building_preprocessing_inputs: dict[str, Any] | None = None
    building_preprocessing_runtime: dict[str, Any] | None = None
    building_preprocessing_mode: str | None = None
    preparation_estimate: dict[str, Any] | None = None
    preparation_estimator_context: dict[str, Any] | None = None
    reuse_strategy: str | None = None
    reuse_source_job_id: str | None = None
    download_receipts: list[MapDownloadReceipt] = field(default_factory=list)
    pending_artifact_keys: list[str] = field(default_factory=list)
    artifact_gc_keys: list[str] = field(default_factory=list)
    admission_cost: int | None = None
    admission_policy_version: str | None = None
    admission_cost_inputs: dict[str, Any] | None = None
    admission_partition: str = "public"
    attempts: int = 0
    max_attempts: int = 3
    worker_id: str | None = None
    scheduler_yielded: bool = False
    started_at: str | None = None
    finished_at: str | None = None
    progress_completed: int | None = None
    progress_total: int | None = None
    progress_phase: str | None = None
    progress_unit: str | None = None
    progress_completed_units: int | None = None
    progress_total_units: int | None = None
    progress_indeterminate: bool | None = None
    events: list[dict[str, Any]] = field(default_factory=list)

    @property
    def compatibility_contract(self) -> int | None:
        """Durable contract the producer signed into these artifacts, or None.

        The producer records it in the artifact metrics. Every control-plane
        version saves those verbatim and exact reuse copies them, so an older
        backend that rewrites this job cannot turn a durable map into a
        map outside the contract. See map_compatibility.py.
        """
        metrics = self.artifact_metrics if isinstance(self.artifact_metrics, dict) else {}
        value = metrics.get(COMPATIBILITY_CONTRACT_METRIC)
        return value if type(value) is int and 1 <= value <= 255 else None

    @property
    def artifact_display_name(self) -> str:
        """Return the immutable pack name available when the job is created."""
        requested = self.request.get("displayName")
        if isinstance(requested, str) and (trimmed := requested.strip()):
            return trimmed
        if trimmed_source := self.source_region.name.strip():
            return trimmed_source
        return "Offline map"

    def to_dict(self, *, include_internal: bool = False) -> dict[str, Any]:
        result = {
            "jobId": self.job_id,
            "status": self.status.value,
            "request": self.request,
            "geometry": self.geometry.to_dict(),
            "sourceRegion": self.source_region.to_dict(include_internal=include_internal),
            "clientInstallationId": self.client_installation_id,
            "clientRequestId": self.client_request_id,
            "installOnDevice": self.install_on_device,
            "createdAt": self.created_at,
            "updatedAt": self.updated_at,
            "error": self.error,
            "errorCode": self.error_code,
            "mapId": self.map_id,
            "packPath": self.pack_path,
            "packBytes": self.pack_bytes,
            "artifacts": [artifact.to_dict() for artifact in self.artifacts],
            "artifactMetrics": self.artifact_metrics,
            "userLabel": self.user_label,
            "catalogPublicationId": self.catalog_publication_id,
            "catalogMapEntryId": self.catalog_map_entry_id,
            "catalogPublicationState": self.catalog_publication_state,
            "reuseStrategy": self.reuse_strategy,
            "downloadCount": len(self.download_receipts),
            "firstDownloadedAt": (
                self.download_receipts[0].downloaded_at
                if self.download_receipts
                else None
            ),
            "lastDownloadedAt": (
                self.download_receipts[-1].downloaded_at
                if self.download_receipts
                else None
            ),
            "attempts": self.attempts,
            "maxAttempts": self.max_attempts,
            "workerId": self.worker_id,
            "startedAt": self.started_at,
            "finishedAt": self.finished_at,
            "serverTiming": self.server_timing(),
            "progress": self.progress(),
            "events": self.events,
            "phaseTimings": self.phase_timings(),
        }
        if self.preparation_estimate is not None:
            result["preparationEstimate"] = self.preparation_estimate
        if include_internal:
            result["buildCacheKey"] = self.build_cache_key
            result["buildCacheAliases"] = self.build_cache_aliases
            result["buildIdentityDerivation"] = self.build_identity_derivation
            result["buildCompatibilityKey"] = self.build_compatibility_key
            result["buildingPreprocessingInputs"] = self.building_preprocessing_inputs
            result["buildingPreprocessingRuntime"] = self.building_preprocessing_runtime
            result["buildingPreprocessingMode"] = self.building_preprocessing_mode
            result["preparationEstimatorContext"] = (
                self.preparation_estimator_context
            )
            result["reuseSourceJobId"] = self.reuse_source_job_id
            result["downloadReceipts"] = [
                receipt.to_dict() for receipt in self.download_receipts
            ]
            result["pendingArtifactKeys"] = self.pending_artifact_keys
            result["artifactGcKeys"] = self.artifact_gc_keys
            result["schedulerYielded"] = self.scheduler_yielded
            result["catalogPublicationError"] = self.catalog_publication_error
            result["catalogPublicationAttempts"] = self.catalog_publication_attempts
            result["catalogPublicationUpdatedAt"] = self.catalog_publication_updated_at
            if self.admission_cost is not None:
                result["admission"] = {
                    "cost": self.admission_cost,
                    "policyVersion": self.admission_policy_version,
                    "inputs": self.admission_cost_inputs,
                    "partition": self.admission_partition,
                }
        return result

    @classmethod
    def from_dict(cls, data: dict[str, Any]) -> "MapJob":
        geometry_data = data["geometry"]
        geometry = NormalizedGeometry(
            mode=GeometryMode(geometry_data["mode"]),
            bounds=Bounds.from_list(geometry_data["bounds"]),
            area_km2=float(geometry_data["areaKm2"]),
            vertex_count=int(geometry_data["vertexCount"]),
            geometry=geometry_data.get("geometry"),
            route_point_count=int(geometry_data.get("routePointCount", 0)),
            corridor_width_m=geometry_data.get("corridorWidthM"),
        )
        (
            admission_cost,
            admission_policy_version,
            admission_cost_inputs,
            admission_partition,
        ) = _admission_metadata(data.get("admission"))
        return cls(
            job_id=str(data["jobId"]),
            status=JobStatus(data["status"]),
            request=dict(data["request"]),
            geometry=geometry,
            source_region=SourceRegion.from_dict(data["sourceRegion"]),
            client_installation_id=data.get("clientInstallationId") or data.get("request", {}).get("clientInstallationId"),
            client_request_id=data.get("clientRequestId") or data.get("request", {}).get("clientRequestId"),
            install_on_device=bool(data.get("installOnDevice", data.get("request", {}).get("installOnDevice", False))),
            created_at=str(data["createdAt"]),
            updated_at=str(data["updatedAt"]),
            error=data.get("error"),
            error_code=data.get("errorCode"),
            map_id=data.get("mapId"),
            pack_path=data.get("packPath"),
            pack_bytes=data.get("packBytes"),
            artifacts=[ArtifactRecord.from_dict(value) for value in data.get("artifacts", [])],
            artifact_metrics=dict(data["artifactMetrics"]) if data.get("artifactMetrics") else None,
            user_label=data.get("userLabel"),
            catalog_publication_id=data.get("catalogPublicationId"),
            catalog_map_entry_id=data.get("catalogMapEntryId"),
            catalog_publication_state=_catalog_publication_state(
                data.get("catalogPublicationState")
            ),
            catalog_publication_error=data.get("catalogPublicationError"),
            catalog_publication_attempts=int(
                data.get("catalogPublicationAttempts", 0)
            ),
            catalog_publication_updated_at=data.get(
                "catalogPublicationUpdatedAt"
            ),
            build_cache_key=data.get("buildCacheKey"),
            build_cache_aliases=_build_cache_aliases(data.get("buildCacheAliases", [])),
            build_identity_derivation=(
                dict(data["buildIdentityDerivation"])
                if data.get("buildIdentityDerivation") is not None
                else None
            ),
            build_compatibility_key=data.get("buildCompatibilityKey"),
            building_preprocessing_inputs=(
                dict(data["buildingPreprocessingInputs"])
                if data.get("buildingPreprocessingInputs") is not None
                else None
            ),
            building_preprocessing_runtime=(
                dict(data["buildingPreprocessingRuntime"])
                if data.get("buildingPreprocessingRuntime") is not None
                else None
            ),
            building_preprocessing_mode=_building_preprocessing_mode(
                data.get("buildingPreprocessingMode")
            ),
            preparation_estimate=_preparation_estimate(
                data.get("preparationEstimate")
            ),
            preparation_estimator_context=_preparation_estimator_context(
                data.get("preparationEstimatorContext")
            ),
            reuse_strategy=data.get("reuseStrategy"),
            reuse_source_job_id=data.get("reuseSourceJobId"),
            download_receipts=[
                MapDownloadReceipt.from_dict(value)
                for value in data.get("downloadReceipts", [])
            ],
            pending_artifact_keys=[str(value) for value in data.get("pendingArtifactKeys", [])],
            artifact_gc_keys=[str(value) for value in data.get("artifactGcKeys", [])],
            admission_cost=admission_cost,
            admission_policy_version=admission_policy_version,
            admission_cost_inputs=admission_cost_inputs,
            admission_partition=admission_partition,
            attempts=int(data.get("attempts", 0)),
            max_attempts=int(data.get("maxAttempts", 3)),
            worker_id=data.get("workerId"),
            scheduler_yielded=bool(data.get("schedulerYielded", False)),
            started_at=data.get("startedAt"),
            finished_at=data.get("finishedAt"),
            progress_completed=_progress_value(data.get("progress"), "completedBlocks"),
            progress_total=_progress_value(data.get("progress"), "totalBlocks"),
            progress_phase=_progress_string(data.get("progress"), "phase"),
            progress_unit=_progress_string(data.get("progress"), "unit"),
            progress_completed_units=_progress_value(data.get("progress"), "completed"),
            progress_total_units=_progress_value(data.get("progress"), "total"),
            progress_indeterminate=_progress_boolean(
                data.get("progress"), "indeterminate"
            ),
            events=list(data.get("events", [])),
        )

    def progress(self) -> dict[str, Any] | None:
        has_blocks = (
            self.progress_completed is not None
            and self.progress_total is not None
            and self.progress_total > 0
        )
        has_units = (
            self.progress_completed_units is not None
            and self.progress_total_units is not None
            and self.progress_total_units > 0
        )
        if not has_blocks and not has_units and self.progress_phase is None:
            return None
        result: dict[str, Any] = {}
        if self.progress_phase is not None:
            result["phase"] = self.progress_phase
        if self.progress_unit is not None:
            result["unit"] = self.progress_unit
        if has_units:
            completed_units = max(
                0, min(self.progress_completed_units, self.progress_total_units)
            )
            result["completed"] = completed_units
            result["total"] = self.progress_total_units
            result["fraction"] = completed_units / self.progress_total_units
        if has_blocks:
            completed_blocks = max(
                0, min(self.progress_completed, self.progress_total)
            )
            result["completedBlocks"] = completed_blocks
            result["totalBlocks"] = self.progress_total
            if "fraction" not in result and self.progress_indeterminate is not True:
                result["fraction"] = completed_blocks / self.progress_total
        if self.progress_indeterminate is not None:
            result["indeterminate"] = self.progress_indeterminate
        return result

    def server_timing(self) -> dict[str, Any]:
        """Return durable lifecycle timings derived from persisted timestamps."""
        return {
            "queueWaitSeconds": _duration_seconds(self.created_at, self.started_at),
            "processingSeconds": _duration_seconds(self.started_at, self.finished_at),
            "totalSeconds": _duration_seconds(self.created_at, self.finished_at),
            "attempts": self.attempts,
        }

    def phase_timings(self) -> list[dict[str, Any]]:
        transitions: list[tuple[str, datetime]] = []
        has_claim_event = False
        for event in self.events:
            if not isinstance(event, dict):
                continue
            status = event.get("status")
            at = _parse_utc(event.get("at"))
            if not isinstance(status, str) or at is None:
                continue
            if status == JobStatus.VALIDATING.value:
                has_claim_event = True
            transitions.append((status, at))

        # Records written before claim events were persisted only have the
        # durable started_at timestamp. Keep those records observable without
        # putting the synthetic transition ahead of an earlier queued event.
        started_at = _parse_utc(self.started_at)
        if started_at is not None and not has_claim_event:
            transitions.append((JobStatus.VALIDATING.value, started_at))

        transitions.sort(key=lambda transition: transition[1])
        normalized_transitions: list[tuple[str, datetime]] = []
        for transition in transitions:
            if (
                normalized_transitions
                and normalized_transitions[-1][0] == transition[0]
            ):
                continue
            normalized_transitions.append(transition)

        timings: list[dict[str, Any]] = []
        finished_at = _parse_utc(self.finished_at)
        for index, (status, phase_started_at) in enumerate(normalized_transitions):
            phase_finished_at = (
                normalized_transitions[index + 1][1]
                if index + 1 < len(normalized_transitions)
                else finished_at
            )
            if (
                phase_finished_at is not None
                and phase_finished_at < phase_started_at
            ):
                phase_finished_at = None
            timing: dict[str, Any] = {
                "status": status,
                "startedAt": _utc_iso(phase_started_at),
                "finishedAt": (
                    _utc_iso(phase_finished_at)
                    if phase_finished_at is not None
                    else None
                ),
            }
            if phase_finished_at is not None:
                duration = (phase_finished_at - phase_started_at).total_seconds()
                if math.isfinite(duration) and duration >= 0:
                    timing["durationSeconds"] = round(float(duration), 6)
            timings.append(timing)
        label_timings = (
            self.artifact_metrics.get("labelPhaseTimings")
            if isinstance(self.artifact_metrics, dict)
            else None
        )
        if isinstance(label_timings, dict):
            for phase, duration in label_timings.items():
                if (
                    isinstance(phase, str)
                    and _is_finite_nonnegative_number(duration)
                ):
                    timings.append(
                        {"status": phase, "durationSeconds": round(float(duration), 6)}
                    )
        building_timings = (
            self.artifact_metrics.get("buildingPhaseTimings")
            if isinstance(self.artifact_metrics, dict)
            else None
        )
        if isinstance(building_timings, dict):
            for phase, duration in building_timings.items():
                if (
                    isinstance(phase, str)
                    and _is_finite_nonnegative_number(duration)
                ):
                    timings.append(
                        {
                            "status": f"building_{phase}",
                            "durationSeconds": round(float(duration), 6),
                        }
                    )
        return timings


def _parse_utc(value: str | None) -> datetime | None:
    if not isinstance(value, str):
        return None
    try:
        if value.endswith("Z"):
            value = value[:-1] + "+00:00"
        parsed = datetime.fromisoformat(value)
        if parsed.tzinfo is None:
            return parsed.replace(tzinfo=timezone.utc)
        return parsed.astimezone(timezone.utc)
    except ValueError:
        return None


def _utc_iso(value: datetime) -> str:
    return value.isoformat().replace("+00:00", "Z")


def _is_finite_nonnegative_number(value: Any) -> bool:
    return (
        isinstance(value, (int, float))
        and not isinstance(value, bool)
        and math.isfinite(float(value))
        and float(value) >= 0
    )


def _progress_value(progress: Any, key: str) -> int | None:
    if not isinstance(progress, dict) or progress.get(key) is None:
        return None
    try:
        return int(progress[key])
    except (TypeError, ValueError):
        return None


def _progress_string(progress: Any, key: str) -> str | None:
    value = progress.get(key) if isinstance(progress, dict) else None
    return value if isinstance(value, str) and value else None


def _progress_boolean(progress: Any, key: str) -> bool | None:
    value = progress.get(key) if isinstance(progress, dict) else None
    return value if isinstance(value, bool) else None


def _build_cache_aliases(value: Any) -> list[str]:
    if (
        not isinstance(value, list)
        or any(
            not isinstance(item, str)
            or re.fullmatch(r"[0-9a-f]{64}", item) is None
            for item in value
        )
        or len(value) != len(set(value))
    ):
        raise ValueError("build cache aliases are invalid")
    return list(value)


def _preparation_estimate(value: Any) -> dict[str, Any] | None:
    if value is None:
        return None
    from .preparation_estimates import validate_preparation_estimate

    try:
        return validate_preparation_estimate(value)
    except (TypeError, ValueError):
        # Preparation estimates are advisory. A future schema or damaged
        # optional field must not make the durable map job unreadable.
        return None


def _preparation_estimator_context(value: Any) -> dict[str, Any] | None:
    if value is None:
        return None
    from .preparation_estimates import validate_estimator_context

    try:
        return validate_estimator_context(value)
    except (TypeError, ValueError):
        return None


def _building_preprocessing_mode(value: Any) -> str | None:
    if value is None:
        return None
    if value not in {"legacy", "shadow", "selected", "chunked_allowlist", "chunked"}:
        raise ValueError("building preprocessing mode is invalid")
    return value


def _admission_metadata(
    value: Any,
) -> tuple[int | None, str | None, dict[str, Any] | None, str]:
    if value is None:
        # Jobs created before cost admission are conservatively treated as
        # public work and are re-estimated from their durable request.
        return None, None, None, "public"
    if not isinstance(value, dict):
        raise ValueError("job admission metadata is invalid")
    cost = value.get("cost")
    policy_version = value.get("policyVersion")
    inputs = value.get("inputs")
    partition = value.get("partition", "public")
    if (
        isinstance(cost, bool)
        or not isinstance(cost, int)
        or cost <= 0
        or not isinstance(policy_version, str)
        or re.fullmatch(r"[a-z0-9][a-z0-9._-]{0,63}", policy_version) is None
        or not isinstance(inputs, dict)
        or partition not in {"public", "operator"}
    ):
        raise ValueError("job admission metadata is invalid")
    return cost, policy_version, dict(inputs), partition


def _duration_seconds(started_at: str | None, finished_at: str | None) -> float | None:
    start = _parse_utc(started_at)
    finish = _parse_utc(finished_at)
    if start is None or finish is None:
        return None
    return max((finish - start).total_seconds(), 0)


def _catalog_publication_state(value: Any) -> str | None:
    if value is None:
        return None
    if value not in {"pending", "finalized", "failed", "quarantined"}:
        raise ValueError("catalog publication state is invalid")
    return str(value)
