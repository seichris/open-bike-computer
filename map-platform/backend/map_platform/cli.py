from __future__ import annotations

import argparse
import json
import os
import time
from dataclasses import asdict
from pathlib import Path

from .admission import QueueAdmissionPolicy
from .artifacts import create_artifact_store_from_environment
from .catalog import (
    CatalogClient,
    backfill_ready_job_artifacts,
    delete_catalog_retention_artifacts,
    publish_ready_job,
    retry_ready_publications,
)
from .generation_profiles import (
    configured_deployment_channel,
    load_generation_profile_policy,
)
from .geofabrik_sources import GeofabrikSourceProvider
from .jobs import ArtifactGarbageCollectionError, JobStore, MapJobService
from .map_buildings import (
    building_block_workers,
    building_preprocessing_scope_mode,
    building_target3_generation_allowlist,
)
from .building_cache_maintenance import (
    DEFAULT_BUILDING_BLOCK_CACHE_MAX_BYTES,
    DEFAULT_BUILDING_BLOCK_CACHE_RETENTION_DAYS,
    prune_building_block_cache,
)
from .building_tasks import (
    DEFAULT_BUILDING_TASK_RETENTION_DAYS,
    BuildingTaskStore,
)
from .building_resource_model import train_resource_model
from .building_operations import building_plan_alerts
from .map_stream_build_identity import (
    image_digest_from_reference,
    verify_map_stream_build_identity,
)
from .monitoring import (
    DEFAULT_MONITORING_RETENTION_DAYS,
    DEFAULT_MONITORING_SUMMARY_RUN_LIMIT,
    MapMonitoringStore,
)
from .pipeline import MapBuildPipeline, PipelinePaths, run_job
from .preparation_estimates import load_estimate_coordinator
from .rate_limits import purge_expired_rate_limits
from .route_elevation_providers import purge_expired_route_elevation_credits
from .resource_report import worker_resource_report
from .source_cache import SourceCache, default_backend_data_root
from .sources import SourceIndex
from .strava_integrations import StravaIntegrationService
from .strava_rides import StravaRideService, StravaSendBudget
from .strava_events import StravaEventService, StravaWebhookConfig
from .strava_settling import StravaRideSettler
from .topography_sources import load_topography_source_policy, require_production_topography_approval
from .worker import (
    ExpiredArtifactCleanupError,
    MapWorker,
    WorkDirectoryCleanupError,
    cleanup_work_dirs,
    expire_ready_jobs,
)


class MaintenanceIterationError(RuntimeError):
    def __init__(self, result: dict[str, object]):
        super().__init__("one or more maintenance tasks failed")
        self.result = result


MAX_CATALOG_PUBLICATION_RETRY_BATCH = 4
MAX_CATALOG_RETENTION_BATCH = 5
MAX_CATALOG_MAINTENANCE_CALLS = 15


def _safe_error_summary(exc: Exception) -> dict[str, object]:
    chain: list[Exception] = []
    current: BaseException | None = exc
    seen: set[int] = set()
    while isinstance(current, Exception) and id(current) not in seen:
        seen.add(id(current))
        chain.append(current)
        current = current.__cause__ or current.__context__

    category = "external_error"
    if any(isinstance(item, PermissionError) for item in chain):
        category = "permission_denied"
    elif any(isinstance(item, FileNotFoundError) for item in chain):
        category = "missing"
    elif any(
        isinstance(item, TimeoutError) or "timeout" in type(item).__name__.lower()
        for item in chain
    ):
        category = "timeout"
    elif any(
        isinstance(item, ConnectionError)
        or "connection" in type(item).__name__.lower()
        for item in chain
    ):
        category = "connection"
    elif any(isinstance(item, OSError) for item in chain):
        category = "os_error"

    result: dict[str, object] = {
        "type": type(exc).__name__,
        "category": category,
    }
    cause_types = [type(item).__name__ for item in chain[1:]]
    if cause_types:
        result["causeTypes"] = cause_types
    for item in chain:
        if isinstance(item, OSError) and item.errno is not None:
            result["errno"] = item.errno
            break
    return result


def _maintenance_failure_detail(
    exc: Exception,
    *,
    data_root: Path,
) -> dict[str, object]:
    detail = _safe_error_summary(exc)
    if isinstance(exc, WorkDirectoryCleanupError):
        failed_work_directories = []
        for path, cause in zip(exc.failed_paths, exc.causes):
            try:
                identifier = str(path.relative_to(data_root))
            except ValueError:
                identifier = path.name
            failed_work_directories.append(
                {
                    "path": identifier,
                    "cause": _safe_error_summary(cause),
                }
            )
        detail.update(
            {
                "removed": exc.removed,
                "failedWorkDirectories": failed_work_directories,
            }
        )
        return detail
    if not isinstance(exc, ExpiredArtifactCleanupError):
        return detail
    job_record_failures = []
    for path, cause in zip(
        exc.failed_job_record_paths,
        exc.job_record_causes,
    ):
        try:
            identifier = str(path.relative_to(data_root))
        except ValueError:
            identifier = path.name
        job_record_failures.append(
            {
                "path": identifier,
                "cause": _safe_error_summary(cause),
            }
        )
    expiry_failures = []
    for job_id, cause in zip(
        exc.failed_expiry_job_ids,
        exc.expiry_causes,
    ):
        expiry_failures.append(
            {
                "jobId": job_id,
                "cause": _safe_error_summary(cause),
            }
        )
    legacy = []
    for path, cause in zip(exc.failed_legacy_paths, exc.legacy_causes):
        try:
            identifier = str(path.relative_to(data_root))
        except ValueError:
            identifier = path.name
        legacy.append(
            {
                "path": identifier,
                "cause": _safe_error_summary(cause),
            }
        )
    objects = []
    artifact_cleanup_failure = None
    if isinstance(exc.object_failure, ArtifactGarbageCollectionError):
        for key, cause in zip(
            exc.object_failure.failed_object_keys,
            exc.object_failure.causes,
        ):
            objects.append(
                {
                    "key": key,
                    "cause": _safe_error_summary(cause),
                }
            )
    elif exc.object_failure is not None:
        artifact_cleanup_failure = _safe_error_summary(exc.object_failure)
    detail.update(
        {
            "removed": exc.removed,
            "failedJobRecords": job_record_failures,
            "failedJobExpirations": expiry_failures,
            "failedLegacyPacks": legacy,
            "failedObjects": objects,
        }
    )
    if artifact_cleanup_failure is not None:
        detail["artifactCleanupFailure"] = artifact_cleanup_failure
    return detail


def _pipeline_producer_identity(
    repo_root: Path,
    worker_image_reference: str,
    *,
    required: bool,
) -> tuple[str | None, str | None]:
    """Load the fail-closed worker identity used by streams and pack reuse."""
    try:
        producer_image_digest = image_digest_from_reference(
            worker_image_reference
        )
        build_identity = verify_map_stream_build_identity(
            repo_root / "map-platform" / "config" / "map-stream-build-identity.json",
            repo_root,
        )
    except (OSError, ValueError):
        if required:
            raise
        return None, None
    return build_identity.producer_build_sha256, producer_image_digest


STRAVA_SETTLE_INTERVAL_SECONDS = 30.0


def _settle_until(
    settler: StravaRideSettler, deadline: float, events: StravaEventService | None = None,
) -> None:
    """Sleep until the next maintenance pass, settling Strava rides every half
    minute meanwhile: their reads are due minutes after a send, not hours."""
    while True:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            return
        time.sleep(min(STRAVA_SETTLE_INTERVAL_SECONDS, remaining))
        try:
            result = settler.settle(
                before=() if events is None else (events.handle_events,),
                after=() if events is None else (events.do_looks,),
            )
        except Exception as exc:  # noqa: BLE001 - the loop must outlive one pass
            print(json.dumps({
                "event": "strava_settle_failed", "error": type(exc).__name__,
            }), flush=True)
            continue
        if result["reads"] or result["settled"]:
            print(json.dumps({"event": "strava_settled", **result}), flush=True)

def _perform_maintenance(
    store: JobStore,
    data_root: Path,
    *,
    retention_days: int,
    artifact_store,
    max_gc_items: int,
    catalog_publication_retry_batch: int = MAX_CATALOG_PUBLICATION_RETRY_BATCH,
    catalog_retention_batch: int = MAX_CATALOG_RETENTION_BATCH,
    monitoring_store: MapMonitoringStore | None = None,
    monitoring_retention_days: int | None = None,
    building_cache_retention_days: int = DEFAULT_BUILDING_BLOCK_CACHE_RETENTION_DAYS,
    building_cache_max_bytes: int = DEFAULT_BUILDING_BLOCK_CACHE_MAX_BYTES,
    building_task_store: BuildingTaskStore | None = None,
    building_task_retention_days: int = DEFAULT_BUILDING_TASK_RETENTION_DAYS,
    catalog_client: CatalogClient | None = None,
    strava_integration: StravaIntegrationService | None = None,
    strava_settler: StravaRideSettler | None = None,
) -> dict[str, object]:
    if not 1 <= catalog_publication_retry_batch <= MAX_CATALOG_PUBLICATION_RETRY_BATCH:
        raise ValueError("catalog publication retry batch is invalid")
    if not 1 <= catalog_retention_batch <= MAX_CATALOG_RETENTION_BATCH:
        raise ValueError("catalog retention batch is invalid")
    catalog_call_budget = (
        catalog_publication_retry_batch + 1 + 2 * catalog_retention_batch
    )
    if catalog_call_budget > MAX_CATALOG_MAINTENANCE_CALLS:
        raise ValueError("catalog maintenance call budget is invalid")
    result: dict[str, object] = {
        "maintenance": True,
        "expired": 0,
        "removedWorkDirs": 0,
        "removedRateLimits": 0,
        "buildingBlockCache": {},
        "catalogMutationCallBudget": catalog_call_budget,
    }
    failures: dict[str, object] = {}

    def prune_building_cache() -> dict[str, int]:
        kwargs: dict[str, object] = {
            "older_than_days": building_cache_retention_days,
            "max_bytes": building_cache_max_bytes,
            "max_items": max_gc_items,
        }
        if building_task_store is not None:
            protection = building_task_store.cache_retention_protection()
            kwargs.update(
                {
                    "protected_cache_identity_sha256s": protection[
                        "protectedCacheIdentitySha256s"
                    ],
                    "protect_all": protection["protectAll"],
                }
            )
        return prune_building_block_cache(
            data_root / "building-cache",
            **kwargs,
        )

    tasks = (
        (
            "catalogPublications",
            lambda: retry_ready_publications(
                store,
                catalog_client,
                artifact_store=artifact_store,
                maximum_jobs=catalog_publication_retry_batch,
            ),
        ),
        (
            "expired",
            lambda: expire_ready_jobs(
                store,
                older_than_days=retention_days,
                artifact_store=artifact_store,
                max_gc_items=max_gc_items,
            ),
        ),
        (
            "catalogRetention",
            lambda: delete_catalog_retention_artifacts(
                store,
                catalog_client,
                artifact_store,
                maximum_artifacts=min(max_gc_items, catalog_retention_batch),
            ),
        ),
        (
            "removedWorkDirs",
            lambda: cleanup_work_dirs(data_root / "work", store),
        ),
        (
            "removedRateLimits",
            lambda: purge_expired_rate_limits(data_root / "rate-limits.sqlite3"),
        ),
        (
            "removedRouteElevationCredits",
            lambda: purge_expired_route_elevation_credits(data_root / "route-elevation.sqlite3"),
        ),
        (
            "buildingBlockCache",
            prune_building_cache,
        ),
    )
    if building_task_store is not None:
        ready_parent_ids = tuple(
            job.job_id
            for job in store.list()
            if getattr(job.status, "value", job.status) == "ready"
        )
        result["buildingTaskReady"] = {}
        tasks += (
            (
                "buildingTaskReady",
                lambda: building_task_store.reconcile_ready_plans(
                    ready_parent_ids
                ),
            ),
        )
        cancelled_parent_ids = tuple(
            job.job_id
            for job in store.list()
            if getattr(job.status, "value", job.status) == "cancelled"
        )
        result["buildingTaskCancellation"] = {}
        tasks += (
            (
                "buildingTaskCancellation",
                lambda: building_task_store.reconcile_cancelled_plans(
                    cancelled_parent_ids
                ),
            ),
        )
        result["buildingTaskEvidence"] = {}
        tasks += (
            (
                "buildingTaskEvidence",
                lambda: building_task_store.prune_terminal_evidence(
                    older_than_days=building_task_retention_days,
                    max_plans=max_gc_items,
                ),
            ),
        )
    if monitoring_store is not None:
        tasks += (
            (
                "monitoring",
                lambda: monitoring_store.reconcile_jobs(store.list()),
            ),
        )
    if strava_integration is not None:
        result["stravaIntegrations"] = {}
        tasks += (
            (
                "stravaIntegrations",
                strava_integration.maintenance,
            ),
        )
    if strava_settler is not None:
        tasks += (("stravaRides", strava_settler.prune),)
    for field, task in tasks:
        try:
            result[field] = task()
        except Exception as exc:
            if field == "expired" and isinstance(
                exc,
                ExpiredArtifactCleanupError,
            ):
                result[field] = exc.expired_jobs
            elif field == "removedWorkDirs" and isinstance(
                exc,
                WorkDirectoryCleanupError,
            ):
                result[field] = exc.removed
            failures[field] = _maintenance_failure_detail(
                exc,
                data_root=data_root,
            )
    if failures:
        result["failures"] = failures
        raise MaintenanceIterationError(result)
    return result


def main() -> int:
    parser = argparse.ArgumentParser(description="Offline map platform operations")
    parser.add_argument("--repo-root", default=os.environ.get("MAP_PLATFORM_REPO_ROOT", Path(__file__).resolve().parents[3]))
    parser.add_argument("--data-root", default=os.environ.get("MAP_PLATFORM_DATA_ROOT"))
    parser.add_argument("--source-index", default=os.environ.get("MAP_PLATFORM_SOURCE_INDEX"))
    subparsers = parser.add_subparsers(dest="command", required=True)

    create_job = subparsers.add_parser("create-job")
    create_job.add_argument("--request-json", required=True, help="JSON map job request")

    get_job = subparsers.add_parser("get-job")
    get_job.add_argument("job_id")

    run = subparsers.add_parser("run-job")
    run.add_argument("job_id")

    backfill_catalog = subparsers.add_parser(
        "backfill-catalog-job",
        help="explicitly verify and copy one filesystem-era READY job into shared storage",
    )
    backfill_catalog.add_argument("job_id")

    monitoring_summary = subparsers.add_parser("monitoring-summary")
    monitoring_summary.add_argument("--window-hours", type=int, default=168)

    subparsers.add_parser("run-next")

    run_until_empty = subparsers.add_parser("run-until-empty")
    run_until_empty.add_argument("--max-jobs", type=int, default=None)

    worker_loop = subparsers.add_parser("worker-loop")
    worker_loop.add_argument("--idle-sleep-seconds", type=float, default=10.0)
    worker_loop.add_argument("--max-jobs", type=int, default=None)
    worker_loop.add_argument(
        "--heartbeat-path",
        default=os.environ.get(
            "MAP_PLATFORM_WORKER_HEARTBEAT_PATH",
            str(Path(os.environ.get("MAP_PLATFORM_DATA_ROOT", "/data")) / "health" / "worker"),
        ),
    )

    maintenance_loop = subparsers.add_parser("maintenance-loop")
    maintenance_loop.add_argument(
        "--retention-days",
        type=int,
        default=int(os.environ.get("MAP_PLATFORM_JOB_RETENTION_DAYS", "30")),
    )
    maintenance_loop.add_argument(
        "--maintenance-interval-seconds",
        type=float,
        default=float(os.environ.get("MAP_PLATFORM_MAINTENANCE_INTERVAL_SECONDS", "3600")),
    )
    maintenance_loop.add_argument(
        "--max-gc-items",
        type=int,
        default=int(os.environ.get("MAP_PLATFORM_MAINTENANCE_MAX_GC_ITEMS", "100")),
    )
    maintenance_loop.add_argument(
        "--catalog-publication-retry-batch",
        type=int,
        default=int(
            os.environ.get(
                "MAP_PLATFORM_CATALOG_PUBLICATION_RETRY_BATCH",
                str(MAX_CATALOG_PUBLICATION_RETRY_BATCH),
            )
        ),
    )
    maintenance_loop.add_argument(
        "--catalog-retention-batch",
        type=int,
        default=int(
            os.environ.get(
                "MAP_PLATFORM_CATALOG_RETENTION_BATCH",
                str(MAX_CATALOG_RETENTION_BATCH),
            )
        ),
    )
    maintenance_loop.add_argument(
        "--building-cache-retention-days",
        type=int,
        default=int(
            os.environ.get(
                "MAP_PLATFORM_BUILDING_BLOCK_CACHE_RETENTION_DAYS",
                str(DEFAULT_BUILDING_BLOCK_CACHE_RETENTION_DAYS),
            )
        ),
    )
    maintenance_loop.add_argument(
        "--building-cache-max-bytes",
        type=int,
        default=int(
            os.environ.get(
                "MAP_PLATFORM_BUILDING_BLOCK_CACHE_MAX_BYTES",
                str(DEFAULT_BUILDING_BLOCK_CACHE_MAX_BYTES),
            )
        ),
    )
    maintenance_loop.add_argument(
        "--building-task-retention-days",
        type=int,
        default=int(
            os.environ.get(
                "MAP_PLATFORM_BUILDING_TASK_RETENTION_DAYS",
                str(DEFAULT_BUILDING_TASK_RETENTION_DAYS),
            )
        ),
    )
    maintenance_loop.add_argument(
        "--heartbeat-path",
        default=os.environ.get(
            "MAP_PLATFORM_MAINTENANCE_HEARTBEAT_PATH",
            str(Path(os.environ.get("MAP_PLATFORM_DATA_ROOT", "/data")) / "health" / "maintenance"),
        ),
    )

    refresh_source = subparsers.add_parser("refresh-source")
    refresh_source.add_argument("region_id")
    refresh_source.add_argument("--force", action="store_true")

    expire = subparsers.add_parser("expire-ready")
    expire.add_argument("--older-than-days", type=int, default=30)

    subparsers.add_parser("cleanup-work")
    promote_catalog = subparsers.add_parser(
        "promote-catalog-map",
        help="validate and production-sign one development catalog map",
    )
    promote_catalog.add_argument("map_entry_id")
    build_plan = subparsers.add_parser(
        "build-plan",
        help="inspect durable internal building chunk plans",
    )
    build_plan_subparsers = build_plan.add_subparsers(
        dest="build_plan_command",
        required=True,
    )
    build_plan_inspect = build_plan_subparsers.add_parser(
        "inspect",
        help="show the parent plan, tasks, and block receipts",
    )
    build_plan_inspect.add_argument("job_id")
    build_plan_inspect.add_argument("--limit", type=int, default=100)
    build_plan_inspect.add_argument("--offset", type=int, default=0)
    build_plan_tasks = build_plan_subparsers.add_parser(
        "tasks",
        help="show durable child task state",
    )
    build_plan_tasks.add_argument("job_id")
    build_plan_tasks.add_argument("--limit", type=int, default=100)
    build_plan_tasks.add_argument("--offset", type=int, default=0)
    build_plan_workload = build_plan_subparsers.add_parser(
        "complete-workload-scan",
        help=(
            "INTERNAL MUTATING: commit an exact source-index workload receipt "
            "under a live fenced lease"
        ),
        description=(
            "INTERNAL MUTATING command: commit an exact source-index workload "
            "receipt under a live fenced lease. This is not an operator "
            "inspection or retry command."
        ),
    )
    build_plan_workload.add_argument("task_id")
    build_plan_workload.add_argument("--worker-id", required=True)
    build_plan_workload.add_argument("--lease-token", required=True)
    build_plan_workload.add_argument("--receipt-json", required=True, type=Path)
    build_plan_workload.add_argument("--peak-rss-bytes", type=int)
    build_plan_resource_model = build_plan_subparsers.add_parser(
        "resource-model",
        help="train a reviewable resource model from retained successful attempts",
    )
    build_plan_resource_model.add_argument(
        "job_id",
        nargs="?",
        help="parent job to scope observations to (omit with --all-plans)",
    )
    build_plan_resource_model.add_argument(
        "--all-plans",
        action="store_true",
        help="aggregate retained observations across every retained parent plan",
    )
    build_plan_resource_model.add_argument(
        "--minimum-observations",
        type=int,
        default=8,
    )
    build_plan_resource_model.add_argument(
        "--safety-margin",
        type=float,
        default=1.10,
    )
    build_plan_alerts_command = build_plan_subparsers.add_parser(
        "alerts",
        help="show read-only operator alerts for a building plan",
    )
    build_plan_alerts_command.add_argument("job_id")
    build_plan_alerts_command.add_argument("--limit", type=int, default=100)
    build_plan_alerts_command.add_argument("--offset", type=int, default=0)
    subparsers.add_parser(
        "resource-report",
        help="print a read-only worker cgroup and memory capability report",
    )
    route_structures = subparsers.add_parser(
        "route-elevation-structures",
        help="build a read-only OSM bridge/tunnel index for route elevation correction",
    )
    route_structures.add_argument("--osm", type=Path, required=True, help="OSM PBF or XML extract")
    route_structures.add_argument("--output", type=Path, required=True, help="new .sqlite3 index path")
    route_structures.add_argument(
        "--source-label",
        required=True,
        help="provenance label, for example geofabrik:europe/france",
    )
    route_structures.add_argument(
        "--bounds",
        type=float,
        nargs=4,
        metavar=("WEST", "SOUTH", "EAST", "NORTH"),
    )

    args = parser.parse_args()
    if args.command == "resource-report":
        print(json.dumps(worker_resource_report(), indent=2, sort_keys=True))
        return 0
    if args.command == "route-elevation-structures":
        from .route_elevation_structures import build_structure_index

        summary = build_structure_index(
            args.osm,
            args.output,
            source_label=args.source_label,
            bounds=tuple(args.bounds) if args.bounds else None,
        )
        print(json.dumps(summary, indent=2, sort_keys=True))
        return 0
    repo_root = Path(args.repo_root).resolve()
    data_root = (
        Path(args.data_root).resolve()
        if args.data_root
        else default_backend_data_root(repo_root)
    )
    source_index_path = (
        Path(args.source_index).resolve()
        if args.source_index
        else repo_root
        / "map-platform"
        / "backend"
        / "config"
        / "source-regions.json"
    )
    store = JobStore(
        data_root / "jobs",
        admission_policy=QueueAdmissionPolicy.from_environment(configured_deployment_channel()),
    )
    building_task_store = BuildingTaskStore(data_root / "building-tasks.sqlite3")
    if args.command == "build-plan":
        if args.build_plan_command == "complete-workload-scan":
            try:
                receipt = json.loads(args.receipt_json.read_bytes())
            except (OSError, TypeError, ValueError) as exc:
                raise SystemExit(f"workload receipt is unavailable: {exc}") from exc
            task = building_task_store.complete_workload_scan(
                args.task_id,
                worker_id=args.worker_id,
                lease_token=args.lease_token,
                workload_receipt=receipt,
                peak_rss_bytes=args.peak_rss_bytes,
            )
            print(json.dumps(asdict(task), indent=2, sort_keys=True))
            return 0
        if args.build_plan_command == "resource-model":
            if (args.job_id is None) == (not args.all_plans):
                raise SystemExit(
                    "build-plan resource-model requires JOB_ID or --all-plans"
                )
            print(
                json.dumps(
                    train_resource_model(
                        building_task_store.resource_model_observations(
                            None if args.all_plans else args.job_id
                        ),
                        minimum_observations=args.minimum_observations,
                        safety_margin=args.safety_margin,
                    ),
                    indent=2,
                    sort_keys=True,
                )
            )
            return 0
        plan = building_task_store.get_plan(args.job_id)
        if plan is None:
            raise SystemExit(f"building plan not found: {args.job_id}")
        if args.build_plan_command == "alerts":
            try:
                alert_report = building_plan_alerts(
                    building_task_store,
                    args.job_id,
                    limit=args.limit,
                    offset=args.offset,
                )
            except ValueError as exc:
                raise SystemExit(str(exc)) from exc
            print(
                json.dumps(
                    alert_report,
                    indent=2,
                    sort_keys=True,
                )
            )
            return 0
        try:
            diagnostic_page = building_task_store.diagnostic_page(
                args.job_id,
                limit=args.limit,
                offset=args.offset,
            )
        except ValueError as exc:
            raise SystemExit(str(exc)) from exc
        tasks = [asdict(task) for task in diagnostic_page["tasks"]]
        page = {
            key: diagnostic_page[key]
            for key in ("limit", "offset", "counts", "hasMore")
        }
        if args.build_plan_command == "tasks":
            print(
                json.dumps(
                    {
                        "plan": plan,
                        "progress": building_task_store.progress(args.job_id),
                        "page": page,
                        "tasks": tasks,
                    },
                    indent=2,
                    sort_keys=True,
                )
            )
        else:
            print(
                json.dumps(
                    {
                        "plan": plan,
                        "progress": building_task_store.progress(args.job_id),
                        "page": page,
                        "tasks": tasks,
                        "workloadReceipts": list(
                            diagnostic_page["workloadReceipts"]
                        ),
                        "receipts": list(diagnostic_page["receipts"]),
                        "attempts": list(diagnostic_page["attempts"]),
                        "resourceModel": building_task_store.resource_model_summary(
                            args.job_id
                        ),
                        "resourceReservations": list(
                            diagnostic_page["resourceReservations"]
                        ),
                        "parentPhaseReservations": list(
                            diagnostic_page["parentPhaseReservations"]
                        ),
                    },
                    indent=2,
                    sort_keys=True,
                )
            )
        return 0
    monitoring_retention_days = int(
        os.environ.get(
            "MAP_PLATFORM_MONITORING_RETENTION_DAYS",
            str(DEFAULT_MONITORING_RETENTION_DAYS),
        )
    )
    monitoring_summary_run_limit = int(
        os.environ.get(
            "MAP_PLATFORM_MONITORING_SUMMARY_RUN_LIMIT",
            str(DEFAULT_MONITORING_SUMMARY_RUN_LIMIT),
        )
    )
    monitoring_store = MapMonitoringStore(
        data_root / "map-monitoring.sqlite3",
        retention_days=monitoring_retention_days,
        summary_run_limit=monitoring_summary_run_limit,
        max_estimate_revisions=int(
            os.environ.get("MAP_PLATFORM_ESTIMATE_MAX_REVISIONS_PER_JOB", "16")
        ),
    )
    source_cache = SourceCache(repo_root, data_root / "source-cache.json", data_root=data_root)
    source_provider = GeofabrikSourceProvider.from_environment(data_root)
    source_index = SourceIndex.from_json(
        source_index_path,
        fallback_provider=source_provider,
        source_cache=source_cache,
    )
    preprocessing_scope_mode = building_preprocessing_scope_mode()
    estimate_coordinator = load_estimate_coordinator(
        repo_root=repo_root,
        data_root=data_root,
        store=store,
        monitoring_store=monitoring_store,
        preprocessing_mode=preprocessing_scope_mode,
    )
    generation_controls = {}
    if args.command == "create-job":
        generation_profile_policy = load_generation_profile_policy(repo_root)
        deployment_channel = configured_deployment_channel()
        require_production_topography_approval(
            generation_profile_policy, load_topography_source_policy(repo_root),
            deployment_channel,
        )
        generation_controls = {
            "building_target3_allowlist": building_target3_generation_allowlist(),
            "generation_profile_policy": generation_profile_policy,
            "deployment_channel": deployment_channel,
        }
    service = MapJobService(
        source_index,
        store,
        estimate_coordinator=estimate_coordinator,
        repo_root=repo_root,
        building_task_store=building_task_store,
        **generation_controls,
    )
    catalog_client = CatalogClient.from_environment()

    if args.command == "backfill-catalog-job":
        if catalog_client is None:
            raise SystemExit("MAP_PLATFORM_CATALOG_URL is required")
        artifact_store = create_artifact_store_from_environment(data_root)
        backfill = backfill_ready_job_artifacts(
            store,
            artifact_store,
            args.job_id,
        )
        job = publish_ready_job(
            store,
            catalog_client,
            args.job_id,
            artifact_store=artifact_store,
        )
        print(
            json.dumps(
                {
                    "jobId": job.job_id,
                    "publicationState": job.catalog_publication_state,
                    "backfill": backfill,
                },
                indent=2,
                sort_keys=True,
            )
        )
        return 0

    if args.command == "promote-catalog-map":
        from .catalog_promotion import (
            promote_catalog_map,
        )
        from .map_signing import load_map_artifact_signer_from_environment

        if catalog_client is None:
            raise SystemExit("MAP_PLATFORM_CATALOG_URL is required")
        signer = load_map_artifact_signer_from_environment()
        if signer is None:
            raise SystemExit("production map stream signing is not enabled")
        producer_build_sha256, producer_image_digest = _pipeline_producer_identity(
            repo_root,
            os.environ.get("MAP_PLATFORM_WORKER_IMAGE_REFERENCE", "").strip(),
            required=True,
        )
        assert producer_build_sha256 is not None
        assert producer_image_digest is not None
        artifact_store = create_artifact_store_from_environment(data_root)
        result = promote_catalog_map(
            args.map_entry_id,
            catalog_client=catalog_client,
            artifact_store=artifact_store,
            signer=signer,
            producer_build_sha256=producer_build_sha256,
            producer_image_digest=producer_image_digest,
            work_root=data_root / "promotions",
            source_policy=load_topography_source_policy(repo_root),
        )
        print(json.dumps(result, indent=2, sort_keys=True))
        return 0

    def create_pipeline() -> MapBuildPipeline:
        from .map_signing import load_map_artifact_signer_from_environment

        map_signer = load_map_artifact_signer_from_environment()
        worker_image_reference = os.environ.get(
            "MAP_PLATFORM_WORKER_IMAGE_REFERENCE",
            "",
        ).strip()
        producer_build_sha256, producer_image_digest = (
            _pipeline_producer_identity(
                repo_root,
                worker_image_reference,
                required=map_signer is not None,
            )
        )
        pipeline = MapBuildPipeline(
            PipelinePaths(
                repo_root=repo_root,
                work_root=data_root / "work",
                pack_root=data_root / "packs",
            ),
            source_cache=source_cache,
            building_scope_mode=preprocessing_scope_mode,
            building_block_workers=building_block_workers(),
            artifact_store=create_artifact_store_from_environment(data_root),
            map_signer=map_signer,
            producer_build_sha256=producer_build_sha256,
            producer_image_digest=producer_image_digest,
            source_preview_geometry_resolver=(
                source_provider.preview_geometry_for_source
                if source_provider is not None
                else None
            ),
            building_task_store=building_task_store,
            deployment_channel=configured_deployment_channel(),
        )
        estimate_coordinator.producer_build_sha256 = producer_build_sha256
        estimate_coordinator.producer_image_digest = producer_image_digest
        return pipeline

    if args.command == "create-job":
        request = json.loads(args.request_json)
        print(
            json.dumps(
                service.create_job(
                    request,
                    admission_partition="operator",
                ).to_dict(),
                indent=2,
                sort_keys=True,
            )
        )
        return 0
    if args.command == "get-job":
        print(json.dumps(service.get_job(args.job_id).to_dict(), indent=2, sort_keys=True))
        return 0
    if args.command == "run-job":
        pipeline = create_pipeline()
        completed = run_job(
            store,
            pipeline,
            args.job_id,
            monitoring_store=monitoring_store,
            estimate_coordinator=estimate_coordinator,
        )
        completed = publish_ready_job(
            store,
            catalog_client,
            completed.job_id,
            artifact_store=pipeline.artifact_store,
        )
        print(
            json.dumps(
                completed.to_dict(),
                indent=2,
                sort_keys=True,
            )
        )
        return 0
    if args.command == "monitoring-summary":
        monitoring_store.reconcile_jobs(store.list())
        print(
            json.dumps(
                monitoring_store.summary(window_hours=args.window_hours),
                indent=2,
                sort_keys=True,
            )
        )
        return 0
    if args.command == "run-next":
        pipeline = create_pipeline()
        result = MapWorker(
            store,
            pipeline,
            monitoring_store=monitoring_store,
            estimate_coordinator=estimate_coordinator,
            catalog_client=catalog_client,
        ).run_next()
        print(
            json.dumps(
                {
                    "workerId": result.worker_id,
                    "processed": result.processed,
                    "job": result.job.to_dict() if result.job else None,
                    "monitoring": result.monitoring_event,
                },
                indent=2,
                sort_keys=True,
            )
        )
        return 0
    if args.command == "run-until-empty":
        pipeline = create_pipeline()
        results = MapWorker(
            store,
            pipeline,
            monitoring_store=monitoring_store,
            estimate_coordinator=estimate_coordinator,
            catalog_client=catalog_client,
        ).run_until_empty(max_jobs=args.max_jobs)
        print(
            json.dumps(
                [
                    {
                        "workerId": result.worker_id,
                        "processed": result.processed,
                        "job": result.job.to_dict() if result.job else None,
                        "monitoring": result.monitoring_event,
                    }
                    for result in results
                ],
                indent=2,
                sort_keys=True,
            )
        )
        return 0
    if args.command == "worker-loop":
        pipeline = create_pipeline()
        heartbeat_path = Path(args.heartbeat_path)
        heartbeat_path.parent.mkdir(parents=True, exist_ok=True)

        def write_worker_heartbeat() -> None:
            heartbeat_path.write_text(str(time.time()))
            estimate_coordinator.publish_worker_capability(worker.worker_id)

        worker = MapWorker(
            store,
            pipeline,
            on_heartbeat=write_worker_heartbeat,
            monitoring_store=monitoring_store,
            estimate_coordinator=estimate_coordinator,
            catalog_client=catalog_client,
        )
        processed = 0
        while args.max_jobs is None or processed < args.max_jobs:
            write_worker_heartbeat()
            result = worker.run_next()
            write_worker_heartbeat()
            if result.processed:
                processed += 1
                event = dict(result.monitoring_event or {})
                event.setdefault("event", "map_job_processed")
                event["processed"] = True
                event.setdefault("workerId", result.worker_id)
                event.setdefault("jobId", result.job.job_id if result.job else None)
                print(json.dumps(event, sort_keys=True), flush=True)
                continue
            time.sleep(args.idle_sleep_seconds)
        return 0
    if args.command == "maintenance-loop":
        artifact_store = create_artifact_store_from_environment(data_root)
        strava_integration = StravaIntegrationService.from_environment(
            data_root=data_root,
            deployment_channel=configured_deployment_channel(),
        )
        strava_settler = StravaRideSettler(StravaRideService(
            integration=strava_integration, budget=StravaSendBudget.from_environment(),
        ))
        strava_events = StravaEventService(strava_settler, StravaWebhookConfig.from_environment())
        heartbeat_path = Path(args.heartbeat_path)
        heartbeat_path.parent.mkdir(parents=True, exist_ok=True)
        while True:
            heartbeat_path.write_text(str(time.time()))
            try:
                maintenance_result = _perform_maintenance(
                    store,
                    data_root,
                    retention_days=args.retention_days,
                    artifact_store=artifact_store,
                    max_gc_items=args.max_gc_items,
                    catalog_publication_retry_batch=(
                        args.catalog_publication_retry_batch
                    ),
                    catalog_retention_batch=args.catalog_retention_batch,
                    monitoring_store=monitoring_store,
                    monitoring_retention_days=monitoring_retention_days,
                    building_cache_retention_days=(
                        args.building_cache_retention_days
                    ),
                    building_cache_max_bytes=args.building_cache_max_bytes,
                    building_task_store=building_task_store,
                    building_task_retention_days=args.building_task_retention_days,
                    catalog_client=catalog_client,
                    strava_integration=strava_integration,
                    strava_settler=strava_settler,
                )
            except MaintenanceIterationError as exc:
                maintenance_result = exc.result
                heartbeat_path.write_text(str(time.time()))
                print(json.dumps(maintenance_result), flush=True)
                raise
            heartbeat_path.write_text(str(time.time()))
            print(
                json.dumps(maintenance_result),
                flush=True,
            )
            _settle_until(
                strava_settler,
                time.monotonic() + max(args.maintenance_interval_seconds, 1.0),
                strava_events,
            )
    if args.command == "refresh-source":
        matches = [region for region in source_index.all_regions(include_dynamic=True) if region.id == args.region_id]
        if not matches:
            raise SystemExit(f"unknown source region: {args.region_id}")
        cached = source_cache.ensure(matches[0], force=args.force)
        print(
            json.dumps(
                {
                    "regionId": cached.region_id,
                    "path": str(cached.path),
                    "bytes": cached.bytes,
                    "sha256": cached.sha256,
                    "cachedAt": cached.cached_at,
                    "sourceUrl": cached.source_url,
                    "resolvedUrl": cached.resolved_url,
                    "etag": cached.etag,
                    "lastModified": cached.last_modified,
                    "downloadedAt": cached.downloaded_at,
                    "validatedAt": cached.validated_at,
                    "sourcePublishedAt": cached.source_published_at,
                },
                indent=2,
                sort_keys=True,
            )
        )
        return 0
    if args.command == "expire-ready":
        print(
            json.dumps(
                {
                    "expired": expire_ready_jobs(
                        store,
                        older_than_days=args.older_than_days,
                        artifact_store=create_artifact_store_from_environment(data_root),
                    )
                },
                indent=2,
            )
        )
        return 0
    if args.command == "cleanup-work":
        print(json.dumps({"removed": cleanup_work_dirs(data_root / "work", store)}, indent=2))
        return 0
    raise AssertionError(args.command)


if __name__ == "__main__":
    raise SystemExit(main())
