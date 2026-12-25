from __future__ import annotations

import html
import logging
import os
import re
import secrets
import time
from dataclasses import asdict
from pathlib import Path
from typing import Any, Literal, Mapping
from urllib.parse import urlencode

try:
    from fastapi import BackgroundTasks, Depends, FastAPI, Header, HTTPException, Query, Request, Response
    from fastapi.responses import FileResponse, HTMLResponse, JSONResponse
except ImportError as exc:  # pragma: no cover - exercised only without the API extra
    BackgroundTasks = Depends = FastAPI = Header = HTTPException = Query = Request = Response = None  # type: ignore[assignment]
    FileResponse = HTMLResponse = JSONResponse = None  # type: ignore[assignment]
    _FASTAPI_IMPORT_ERROR: ImportError | None = exc
else:
    _FASTAPI_IMPORT_ERROR = None

from .admin_fulfillment import (
    SourceOperationConflict,
    SourceOperations,
    fulfillment_maps,
    operator_zip,
    production_inventory,
    queue_fulfillment_map,
)
from .admin_inventory import map_inventory
from .admission import AdmissionCapacityError, QueueAdmissionPolicy
from .app_attest import (
    APP_ATTEST_ATTESTATION_PURPOSE,
    APP_ATTEST_MAP_CREATE_PURPOSE,
    APP_ATTEST_MAX_ASSERTION_BYTES,
    APP_ATTEST_MAX_OBJECT_BYTES,
    AppAttestationVerifying,
    AppAttestError,
    AppAttestStore,
    decode_base64,
    production_app_attest_verifier,
)
from .artifacts import BIKE_MAP_STREAM_FORMAT, create_artifact_store_from_environment
from .catalog import (
    CatalogClient,
    CatalogPublicationError,
    catalog_status_from_environment,
    publish_ready_job,
)
from .building_tasks import BuildingTaskStore
from .building_operations import building_plan_alerts
from .komoot import KomootError, KomootPartner, Publications, tour_link
from .downloads import DownloadSigner, DownloadTokenError
from .generation_profiles import (
    configured_deployment_channel,
    load_generation_profile_policy,
)
from .geofabrik_sources import GeofabrikSourceProvider
from .installations import InstallationCredentialError, InstallationCredentialStore
from .jobs import (
    JobClaimError,
    JobStore,
    MapJobNotReadyForReceiptError,
    MapJobService,
    UnsupportedRendererTargetError,
)
from .limits import JobLimits
from .map_buildings import (
    building_block_workers,
    building_preprocessing_scope_mode,
    building_target3_generation_allowlist,
)
from .map_pois import poi_target5_generation_allowlist, poi_contours_generation_allowlist
from .map_signing import map_stream_generation_enabled
from .map_stream_hardware_requirements import load_hardware_requirements
from .map_stream_rollout import (
    MapStreamRolloutMode,
    MapStreamRolloutPolicy,
    configured_map_stream_rollout_mode,
    load_approved_promotions,
    parse_map_stream_app_build,
    parse_map_stream_app_build_sha256,
    parse_map_stream_app_git_sha,
    parse_map_stream_trust_capabilities,
)
from .map_stream_trust_registry import trusted_key_fingerprints
from .models import JobStatus
from .monitoring import (
    DEFAULT_MONITORING_RETENTION_DAYS,
    DEFAULT_MONITORING_SUMMARY_RUN_LIMIT,
    MapMonitoringStore,
)
from .pipeline import MapBuildPipeline, PipelinePaths, run_job
from .preparation_estimates import (
    PreparationEstimateMode,
    load_estimate_coordinator,
)
from .rate_limits import (
    ClientAddressResolver,
    PersistentRateLimiter,
    RateLimitExceeded,
    RateLimitPolicy,
)
from .bicycle_detour_service import (
    BicycleDetourBusyError,
    BicycleDetourRequestError,
    BicycleDetourService,
    BicycleDetourUnavailableError,
)
from .bicycle_route_service import (
    BicycleRouteBusyError,
    BicycleRouteRequestError,
    BicycleRouteService,
    BicycleRouteUnavailableError,
)
from .request_limits import RequestBodyLimitMiddleware
from .route_elevation_providers import ElevationTransport
from .route_elevation_service import (
    RouteElevationBusyError,
    RouteElevationRequestError,
    RouteElevationService,
)
from .source_cache import (
    SourceCache,
    SourceCacheError,
    default_backend_data_root,
)
from .sources import SourceIndex
from .topography_sources import (
    load_topography_source_policy,
    require_production_topography_approval,
    topography_generation_enabled,
)
from .strava_client import StravaTransport
from .strava_development import DEVELOPMENT_HEADER, StravaDevelopmentBridge
from .strava_events import StravaEventService, StravaWebhookConfig
from .strava_settling import StravaRideSettler
from .strava_rides import (
    StravaRideService,
    StravaSendBudget,
    parse_report,
    parse_ride_states,
    parse_send_request,
)
from .strava_integrations import (
    STRAVA_AUTHORIZATION_ID_PATTERN,
    STRAVA_SIGN_IN_CONFIRMATION_HEADER,
    StravaIntegrationError,
    StravaIntegrationService,
)
from .worker import MapWorker, cleanup_work_dirs, expire_ready_jobs


_LOGGER = logging.getLogger(__name__)


def _project_building_progress(
    result: dict[str, Any],
    building_progress: Mapping[str, Any] | None,
) -> None:
    """Project coordinator progress into the existing parent-job response.

    The durable coordinator owns aggregate block receipts, but older workers
    may still persist the legacy ``progress`` counters on the parent job.  Add
    only fields that are not already present so those counters retain their
    original meaning while new clients can consume chunk-level telemetry.
    ``buildingProgress`` is an explicit, additive copy for clients that need
    the coordinator state without guessing which producer supplied a field.
    """

    if not isinstance(building_progress, Mapping):
        return
    projected = dict(building_progress)
    if projected.get("state") == "observed":
        # Shadow planning is diagnostic evidence, not executable progress for
        # the authoritative legacy parent job.
        result["buildingPlanObservation"] = projected
        return
    existing = result.get("progress")
    merged = dict(existing) if isinstance(existing, dict) else {}
    for key, value in projected.items():
        merged.setdefault(key, value)
    result["progress"] = merged
    result["buildingProgress"] = projected


_STRAVA_EVENT_PATH = re.compile(r"(/v1/integrations/strava/events/)[^?\s\"]*")


class _StravaEventPathFilter(logging.Filter):
    """Blank the secret segment of the Strava webhook address in access logs."""

    def filter(self, record: logging.LogRecord) -> bool:
        if isinstance(record.args, tuple):
            record.args = tuple(
                _STRAVA_EVENT_PATH.sub(r"\1<redacted>", value) if isinstance(value, str) else value
                for value in record.args
            )
        elif isinstance(record.msg, str):
            record.msg = _STRAVA_EVENT_PATH.sub(r"\1<redacted>", record.msg)
        return True


def _redact_strava_event_paths() -> None:
    logger = logging.getLogger("uvicorn.access")
    if not any(isinstance(item, _StravaEventPathFilter) for item in logger.filters):
        logger.addFilter(_StravaEventPathFilter())

def create_app(
    *,
    strava_transport: StravaTransport | None = None,
    strava_clock=time.time,
    komoot_transport=None,
    app_attest_verifier: AppAttestationVerifying | None = None,
    route_elevation_transport: ElevationTransport | None = None,
    bicycle_routing_transport: ElevationTransport | None = None,
):
    if _FASTAPI_IMPORT_ERROR is not None:
        raise RuntimeError(
            "Install backend API dependencies with "
            "`python -m pip install -e '.[api]'` from map-platform/backend"
        ) from _FASTAPI_IMPORT_ERROR

    repo_root = Path(os.environ.get("MAP_PLATFORM_REPO_ROOT", Path(__file__).resolve().parents[3]))
    source_index_path = Path(
        os.environ.get(
            "MAP_PLATFORM_SOURCE_INDEX",
            repo_root / "map-platform" / "backend" / "config" / "source-regions.json",
        )
    )
    configured_data_root = os.environ.get("MAP_PLATFORM_DATA_ROOT")
    data_root = (
        Path(configured_data_root)
        if configured_data_root
        else default_backend_data_root(repo_root)
    )
    deployment_channel = configured_deployment_channel()
    max_request_body_bytes = int(
        os.environ.get("MAP_PLATFORM_MAX_REQUEST_BODY_BYTES", "2097152")
    )
    admin_token = os.environ.get("MAP_PLATFORM_ADMIN_TOKEN")
    installation_secret = os.environ.get("MAP_PLATFORM_INSTALLATION_SECRET", "")
    previous_installation_secrets = [
        value
        for value in os.environ.get(
            "MAP_PLATFORM_INSTALLATION_PREVIOUS_SECRETS",
            "",
        ).split(",")
        if value
    ]
    installation_store = InstallationCredentialStore(
        installation_secret,
        previous_secrets=previous_installation_secrets,
    )
    app_attest_store = AppAttestStore(
        data_root / "app-attest.sqlite3",
        app_attest_verifier or production_app_attest_verifier(deployment_channel),
        challenge_ttl_seconds=int(
            os.environ.get("MAP_PLATFORM_APP_ATTEST_CHALLENGE_TTL_SECONDS", "300")
        ),
    )
    download_secret = os.environ.get("MAP_PLATFORM_DOWNLOAD_SECRET") or installation_secret
    download_signer = DownloadSigner(download_secret)
    artifact_store = create_artifact_store_from_environment(
        data_root,
        credential_scope="api",
    )
    catalog_client = CatalogClient.from_environment()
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
    komoot_partner = KomootPartner(data_root, komoot_transport)
    komoot_catalog = Publications(data_root)
    komoot_start_limit = RateLimitPolicy("komoot-connect", 10, 3600)
    komoot_import_limit = RateLimitPolicy(
        "komoot-route-import",
        int(os.getenv("MAP_PLATFORM_KOMOOT_ROUTE_IMPORT_LIMIT_PER_HOUR", "30")),
        3600,
    )
    komoot_limit = RateLimitPolicy("komoot-installation", 90, 60)
    strava_bridge = StravaDevelopmentBridge.from_environment(deployment_channel)
    strava_integration = StravaIntegrationService.from_environment(
        data_root=data_root,
        deployment_channel=deployment_channel,
        transport=strava_transport,
        clock=strava_clock,
        development_owner=(
            (strava_bridge.installation_id, strava_bridge.athlete_id)
            if strava_bridge is not None
            and strava_bridge.installation_id is not None
            and strava_bridge.athlete_id is not None
            else None
        ),
        development_open=(
            strava_bridge is not None and strava_bridge.allow_all
            and deployment_channel == "production"
        ),
    )
    strava_rides = StravaRideService(
        integration=strava_integration, budget=StravaSendBudget.from_environment(),
    )
    strava_events = StravaEventService(
        StravaRideSettler(strava_rides), StravaWebhookConfig.from_environment(),
    )
    # The webhook's address holds a secret: no access log line may carry it.
    _redact_strava_event_paths()
    strava_forwarding = strava_bridge is not None and deployment_channel == "development"
    if strava_forwarding and strava_integration.config.is_fully_configured:
        raise ValueError("Strava development forwarding cannot use local OAuth credentials")
    rate_limiter = PersistentRateLimiter(
        data_root / "rate-limits.sqlite3",
        installation_secret,
    )
    client_address_resolver = ClientAddressResolver.from_environment()
    public_request_policy = RateLimitPolicy(
        "public-request-ip",
        int(os.environ.get("MAP_PLATFORM_PUBLIC_REQUEST_LIMIT_PER_MINUTE", "240")),
        60,
    )
    installation_issue_policy = RateLimitPolicy(
        "installation-issue-ip",
        int(os.environ.get("MAP_PLATFORM_INSTALLATION_ISSUE_LIMIT_PER_DAY", "3")),
        86_400,
    )
    app_attest_rotation_ip_policy = RateLimitPolicy(
        "app-attest-rotation-ip",
        int(os.environ.get("MAP_PLATFORM_APP_ATTEST_ROTATION_IP_LIMIT_PER_DAY", "12")),
        86_400,
    )
    app_attest_rotation_installation_policy = RateLimitPolicy(
        "app-attest-rotation-installation",
        int(os.environ.get("MAP_PLATFORM_APP_ATTEST_ROTATION_LIMIT_PER_DAY", "3")),
        86_400,
    )
    map_create_ip_policy = RateLimitPolicy(
        "map-create-ip",
        int(os.environ.get("MAP_PLATFORM_MAP_CREATE_IP_LIMIT_PER_DAY", "20")),
        86_400,
    )
    map_create_installation_policy = RateLimitPolicy(
        "map-create-installation",
        int(os.environ.get("MAP_PLATFORM_MAP_CREATE_LIMIT_PER_HOUR", "4")),
        3_600,
    )
    download_url_ip_policy = RateLimitPolicy(
        "download-url-ip",
        int(os.environ.get("MAP_PLATFORM_DOWNLOAD_URL_IP_LIMIT_PER_HOUR", "60")),
        3_600,
    )
    download_url_installation_policy = RateLimitPolicy(
        "download-url-installation",
        int(os.environ.get("MAP_PLATFORM_DOWNLOAD_URL_LIMIT_PER_HOUR", "30")),
        3_600,
    )
    strava_oauth_start_ip_policy = RateLimitPolicy(
        "strava-oauth-start-ip",
        int(os.environ.get("MAP_PLATFORM_STRAVA_OAUTH_START_LIMIT_PER_HOUR", "10")),
        3_600,
    )
    strava_oauth_start_installation_policy = RateLimitPolicy(
        "strava-oauth-start-installation",
        int(os.environ.get("MAP_PLATFORM_STRAVA_OAUTH_START_LIMIT_PER_HOUR", "10")),
        3_600,
    )
    strava_route_import_ip_policy = RateLimitPolicy(
        "strava-route-import-ip",
        int(os.environ.get("MAP_PLATFORM_STRAVA_ROUTE_IMPORT_LIMIT_PER_HOUR", "30")),
        3_600,
    )
    strava_route_import_installation_policy = RateLimitPolicy(
        "strava-route-import-installation",
        int(os.environ.get("MAP_PLATFORM_STRAVA_ROUTE_IMPORT_LIMIT_PER_HOUR", "30")),
        3_600,
    )
    strava_route_list_ip_policy = RateLimitPolicy(
        "strava-route-list-ip",
        int(os.environ.get("MAP_PLATFORM_STRAVA_ROUTE_LIST_LIMIT_PER_HOUR", "120")),
        3_600,
    )
    strava_route_list_installation_policy = RateLimitPolicy(
        "strava-route-list-installation",
        int(os.environ.get("MAP_PLATFORM_STRAVA_ROUTE_LIST_LIMIT_PER_HOUR", "120")),
        3_600,
    )
    strava_route_validation_ip_policy = RateLimitPolicy(
        "strava-route-validation-ip",
        int(os.environ.get("MAP_PLATFORM_STRAVA_ROUTE_VALIDATION_LIMIT_PER_HOUR", "60")),
        3_600,
    )
    strava_route_validation_installation_policy = RateLimitPolicy(
        "strava-route-validation-installation",
        int(os.environ.get("MAP_PLATFORM_STRAVA_ROUTE_VALIDATION_LIMIT_PER_HOUR", "60")),
        3_600,
    )
    # At most one confirmation follows each sign-in, so they share its limit.
    strava_sign_in_confirmation_ip_policy = RateLimitPolicy(
        "strava-sign-in-confirmation-ip",
        int(os.environ.get("MAP_PLATFORM_STRAVA_OAUTH_START_LIMIT_PER_HOUR", "10")),
        3_600,
    )
    strava_sign_in_confirmation_installation_policy = RateLimitPolicy(
        "strava-sign-in-confirmation-installation",
        int(os.environ.get("MAP_PLATFORM_STRAVA_OAUTH_START_LIMIT_PER_HOUR", "10")),
        3_600,
    )
    strava_upload_token_ip_policy = RateLimitPolicy(
        "strava-upload-token-ip",
        int(os.environ.get("MAP_PLATFORM_STRAVA_UPLOAD_TOKEN_LIMIT_PER_HOUR", "60")),
        3_600,
    )
    strava_upload_token_installation_policy = RateLimitPolicy(
        "strava-upload-token-installation",
        int(os.environ.get("MAP_PLATFORM_STRAVA_UPLOAD_TOKEN_LIMIT_PER_HOUR", "60")),
        3_600,
    )
    # Send requests, reports and state reads of ride upload share one limit.
    strava_ride_ip_policy = RateLimitPolicy(
        "strava-ride-ip",
        int(os.environ.get("MAP_PLATFORM_STRAVA_RIDE_REQUEST_LIMIT_PER_HOUR", "240")),
        3_600,
    )
    strava_ride_installation_policy = RateLimitPolicy(
        "strava-ride-installation",
        int(os.environ.get("MAP_PLATFORM_STRAVA_RIDE_REQUEST_LIMIT_PER_HOUR", "240")),
        3_600,
    )
    strava_disconnect_ip_policy = RateLimitPolicy(
        "strava-disconnect-ip",
        int(os.environ.get("MAP_PLATFORM_STRAVA_DISCONNECT_LIMIT_PER_HOUR", "30")),
        3_600,
    )
    route_elevation_ip_policy = RateLimitPolicy(
        "route-elevation-ip",
        int(os.environ.get("MAP_PLATFORM_ROUTE_ELEVATION_IP_LIMIT_PER_HOUR", "60")),
        3_600,
    )
    route_elevation_installation_hour_policy = RateLimitPolicy(
        "route-elevation-installation-hour",
        int(os.environ.get("MAP_PLATFORM_ROUTE_ELEVATION_LIMIT_PER_HOUR", "30")),
        3_600,
    )
    route_elevation_installation_day_policy = RateLimitPolicy(
        "route-elevation-installation-day",
        int(os.environ.get("MAP_PLATFORM_ROUTE_ELEVATION_LIMIT_PER_DAY", "120")),
        86_400,
    )
    route_elevation_requires_app_attest = os.environ.get(
        "MAP_PLATFORM_ROUTE_ELEVATION_REQUIRE_APP_ATTEST", "true"
    ).strip().lower() not in {"0", "false", "no"}
    bicycle_detour_ip_policy = RateLimitPolicy(
        "bicycle-detour-ip",
        int(os.environ.get("MAP_PLATFORM_BICYCLE_DETOUR_IP_LIMIT_PER_HOUR", "120")),
        3_600,
    )
    bicycle_detour_installation_hour_policy = RateLimitPolicy(
        "bicycle-detour-installation-hour",
        int(os.environ.get("MAP_PLATFORM_BICYCLE_DETOUR_LIMIT_PER_HOUR", "60")),
        3_600,
    )
    bicycle_detour_installation_day_policy = RateLimitPolicy(
        "bicycle-detour-installation-day",
        int(os.environ.get("MAP_PLATFORM_BICYCLE_DETOUR_LIMIT_PER_DAY", "300")),
        86_400,
    )
    bicycle_detour_requires_app_attest = os.environ.get(
        "MAP_PLATFORM_BICYCLE_DETOUR_REQUIRE_APP_ATTEST", "true"
    ).strip().lower() not in {"0", "false", "no"}
    bicycle_route_ip_policy = RateLimitPolicy(
        "bicycle-route-ip",
        int(os.environ.get("MAP_PLATFORM_BICYCLE_ROUTE_IP_LIMIT_PER_HOUR", "480")),
        3_600,
    )
    bicycle_route_installation_hour_policy = RateLimitPolicy(
        "bicycle-route-installation-hour",
        int(os.environ.get("MAP_PLATFORM_BICYCLE_ROUTE_LIMIT_PER_HOUR", "240")),
        3_600,
    )
    bicycle_route_installation_day_policy = RateLimitPolicy(
        "bicycle-route-installation-day",
        int(os.environ.get("MAP_PLATFORM_BICYCLE_ROUTE_LIMIT_PER_DAY", "1200")),
        86_400,
    )
    bicycle_route_requires_app_attest = os.environ.get(
        "MAP_PLATFORM_BICYCLE_ROUTE_REQUIRE_APP_ATTEST", "true"
    ).strip().lower() not in {"0", "false", "no"}
    rollout_approvals_path = Path(
        os.environ.get(
            "MAP_PLATFORM_MAP_STREAM_ROLLOUT_APPROVALS",
            repo_root / "map-platform" / "config" / "map-stream-rollout-approvals.json",
        )
    )
    rollout_mode = configured_map_stream_rollout_mode()
    rollout_controls: dict[str, Any] = {}
    if rollout_mode in {
        MapStreamRolloutMode.PERCENTAGE,
        MapStreamRolloutMode.ALL,
    }:
        map_stream_trust_path = Path(
            os.environ.get(
                "MAP_PLATFORM_MAP_STREAM_TRUST_REGISTRY",
                repo_root / "map-platform" / "config" / "map-stream-trust.json",
            )
        )
        hardware_requirements_path = Path(
            os.environ.get(
                "MAP_PLATFORM_MAP_STREAM_HARDWARE_REQUIREMENTS",
                repo_root / "map-platform" / "config" / "map-stream-hardware-gate.json",
            )
        )
        hardware_requirements = load_hardware_requirements(
            hardware_requirements_path
        )
        rollout_controls = {
            "approved_promotions_by_id": load_approved_promotions(
                rollout_approvals_path
            ),
            "trusted_signing_keys": trusted_key_fingerprints(
                map_stream_trust_path
            ),
            "current_requirements_sha256": hardware_requirements.sha256,
        }
    map_stream_rollout = MapStreamRolloutPolicy.from_environment(
        **rollout_controls
    )
    inline_worker_enabled = os.environ.get(
        "MAP_PLATFORM_INLINE_WORKER_ENABLED",
        "0",
    ).strip().lower() in {"1", "true", "yes"}
    limits = JobLimits(max_active_jobs=int(os.environ.get("MAP_PLATFORM_MAX_ACTIVE_JOBS", "25")))
    admission_policy = QueueAdmissionPolicy.from_environment(deployment_channel)
    source_cache = SourceCache(repo_root, data_root / "source-cache.json", data_root=data_root)
    source_provider = GeofabrikSourceProvider.from_environment(data_root)
    job_store = JobStore(
        data_root / "jobs",
        admission_policy=admission_policy,
    )
    building_task_store = BuildingTaskStore(data_root / "building-tasks.sqlite3")
    preprocessing_scope_mode = building_preprocessing_scope_mode()
    estimate_coordinator = load_estimate_coordinator(
        repo_root=repo_root,
        data_root=data_root,
        store=job_store,
        monitoring_store=monitoring_store,
        preprocessing_mode=preprocessing_scope_mode,
    )
    generation_profile_policy = load_generation_profile_policy(repo_root)
    topography_source_policy = load_topography_source_policy(repo_root)
    require_production_topography_approval(
        generation_profile_policy, topography_source_policy, deployment_channel,
    )
    route_elevation_service = RouteElevationService.from_environment(
        data_root=data_root,
        pseudonym_secret=installation_secret,
        topography_policy=topography_source_policy,
        deployment_channel=deployment_channel,
        transport=route_elevation_transport,
    )
    bicycle_detour_service = BicycleDetourService.from_environment(
        transport=bicycle_routing_transport,
    )
    bicycle_route_service = BicycleRouteService.from_environment(
        transport=bicycle_routing_transport,
    )
    service = MapJobService(
        SourceIndex.from_json(source_index_path, fallback_provider=source_provider, source_cache=source_cache),
        job_store,
        limits=limits,
        building_target3_allowlist=building_target3_generation_allowlist(),
        poi_target5_allowlist=poi_target5_generation_allowlist(),
        poi_contours_allowlist=poi_contours_generation_allowlist(),
        generation_profile_policy=generation_profile_policy,
        deployment_channel=deployment_channel,
        estimate_coordinator=estimate_coordinator,
        repo_root=repo_root,
        building_task_store=building_task_store,
    )
    source_operations = SourceOperations(service, source_cache)
    pipeline = MapBuildPipeline(
        PipelinePaths(repo_root=repo_root, work_root=data_root / "work", pack_root=data_root / "packs"),
        source_cache=source_cache,
        building_scope_mode=preprocessing_scope_mode,
        building_block_workers=building_block_workers(),
        source_preview_geometry_resolver=(
            source_provider.preview_geometry_for_source
            if source_provider is not None
            else None
        ),
        building_task_store=building_task_store,
        deployment_channel=deployment_channel,
    )

    app = FastAPI(title="Open Bike Computer Offline Map Platform", version="0.1.0")
    app.add_middleware(
        RequestBodyLimitMiddleware,
        max_body_bytes=max_request_body_bytes,
        body_limits={
            ("POST", "/v1/integrations/komoot/routes/import"): 8192,
            ("POST", "/v1/route-elevation-profiles"): 1024 * 1024,
            ("POST", "/v1/bicycle-detours"): 16 * 1024,
            ("POST", "/v1/bicycle-routes"): 16 * 1024,
            **({(method, path): 5*1024*1024 for method, path in (("PUT", "/v1/social/me/avatar"), ("POST", "/v1/social/routes"), ("POST", "/v1/social/activities"),
                                                                          ("POST", "/v1/social/internal/website/routes"),
                                                                          ("PUT", "/v1/social/library/routes/*"))}
               if os.environ.get("BICINO_SOCIAL_ENABLED", "false").lower() == "true" else {}),
        },
    )
    app.state.artifact_store = artifact_store
    app.state.installation_store = installation_store
    app.state.app_attest_store = app_attest_store
    app.state.job_store = service.store
    app.state.building_task_store = building_task_store
    app.state.monitoring_store = monitoring_store
    app.state.preparation_estimate_mode = estimate_coordinator.mode.value
    app.state.map_stream_rollout = map_stream_rollout
    app.state.rate_limiter = rate_limiter
    app.state.catalog_client = catalog_client
    app.state.strava_integration = strava_integration
    app.state.route_elevation_service = route_elevation_service
    app.state.bicycle_detour_service = bicycle_detour_service
    app.state.bicycle_route_service = bicycle_route_service

    def client_ip(request: Request) -> str:
        return client_address_resolver.resolve(
            request.client.host if request.client is not None else None,
            request.headers.get("x-forwarded-for"),
        )

    def rate_limit_error(exc: RateLimitExceeded) -> HTTPException:
        return HTTPException(
            status_code=429,
            detail="request rate limit exceeded",
            headers={"Retry-After": str(exc.retry_after_seconds)},
        )

    @app.exception_handler(StravaIntegrationError)
    async def strava_integration_error(
        request: Request,
        exc: StravaIntegrationError,
    ) -> JSONResponse:
        del request
        headers = {"Cache-Control": "private, no-store"}
        if exc.retry_after_seconds is not None:
            headers["Retry-After"] = str(exc.retry_after_seconds)
        return JSONResponse(
            status_code=exc.status_code,
            content={"code": exc.code, "message": exc.safe_message},
            headers=headers,
        )

    @app.exception_handler(AppAttestError)
    async def app_attest_error(
        request: Request,
        exc: AppAttestError,
    ) -> JSONResponse:
        _LOGGER.warning(
            "App Attest rejected path=%s code=%s reason=%s",
            request.url.path,
            exc.code,
            exc.safe_message,
        )
        return JSONResponse(
            status_code=exc.status_code,
            content={
                "detail": {
                    "code": exc.code,
                    "message": exc.safe_message,
                }
            },
            headers={"Cache-Control": "private, no-store"},
        )

    def enforce_rate_limits(
        *rules: tuple[RateLimitPolicy, str],
    ) -> None:
        try:
            rate_limiter.consume_many(rules)
        except RateLimitExceeded as exc:
            raise rate_limit_error(exc) from exc

    async def captured_request_body(request: Request) -> bytes:
        # FastAPI caches the body while resolving dependencies. Supplying the
        # exact bytes to a synchronous handler keeps the existing thread-pool
        # execution model while binding App Attest to the transmitted payload.
        return await request.body()

    def is_public_api_request(request: Request) -> bool:
        path = request.url.path
        if request.method == "POST" and (
            (path.startswith("/v1/map-jobs/") and path.endswith("/run"))
            or (
                path.startswith("/v1/source-regions/")
                and path.endswith("/cache")
            )
        ):
            return False
        return (
            path in {
                "/v1/installations",
                "/v1/installations/app-attest/challenges",
            }
            or path.startswith("/v1/integrations/komoot/")
            or path == "/v1/capabilities"
            or path == "/v1/integrations/strava/oauth/callback"
            or path == "/v1/source-regions"
            or path == "/v1/route-elevation-profiles"
            or path == "/v1/bicycle-detours"
            or path == "/v1/bicycle-routes"
            or path == "/v1/map-jobs"
            or path.startswith(("/v1/map-jobs/", "/v1/map-packs/"))
        )

    @app.middleware("http")
    async def limit_public_requests(request: Request, call_next):
        if is_public_api_request(request):
            try:
                rate_limiter.consume(public_request_policy, client_ip(request))
            except RateLimitExceeded as exc:
                return JSONResponse(
                    status_code=429,
                    content={"detail": "request rate limit exceeded"},
                    headers={"Retry-After": str(exc.retry_after_seconds)},
                )
        return await call_next(request)

    def public_job(
        job,
        installation_id: str | None,
        client_trust_capabilities: frozenset[tuple[str, str]],
        client_app_build: str | None,
        client_app_git_sha: str | None,
        client_app_build_sha256: str | None,
        reader_contract: str | None = None,
    ) -> dict[str, Any]:
        result = job.to_dict()
        if job.status == JobStatus.QUEUED or job.scheduler_yielded:
            result["queuePosition"] = job_store.queue_position(job.job_id)
        _project_building_progress(
            result,
            building_task_store.progress(job.job_id),
        )
        public_artifacts: list[dict[str, Any]] = []
        stream_allowed = False
        for artifact in result.get("artifacts", []):
            if artifact.get("format") != BIKE_MAP_STREAM_FORMAT:
                public_artifacts.append(artifact)
                continue
            if not map_stream_rollout.allows_artifact(
                installation_id,
                artifact.get("signatureKeyId"),
                artifact.get("signatureKeySha256"),
                artifact.get("producerBuildSha256"),
                artifact.get("producerImageDigest"),
                client_trust_capabilities,
                client_app_build,
                client_app_git_sha,
                client_app_build_sha256,
                compatibility_contract=job.compatibility_contract,
            ):
                continue
            stream_allowed = True
            public_artifacts.append(
                {
                    **artifact,
                    **map_stream_rollout.artifact_delivery_requirements(
                        client_app_build, client_app_git_sha, client_app_build_sha256,
                        reader_contract=reader_contract,
                        compatibility_contract=job.compatibility_contract,
                    ),
                }
            )
        result["artifacts"] = public_artifacts
        if not stream_allowed and isinstance(result.get("artifactMetrics"), dict):
            result["artifactMetrics"] = {
                key: value
                for key, value in result["artifactMetrics"].items()
                if not key.startswith("stream")
            } or None
        if estimate_coordinator.mode != PreparationEstimateMode.PUBLIC:
            result.pop("preparationEstimate", None)
        return result

    def client_map_stream_trust_capabilities(
        header_value: str | None,
    ) -> frozenset[tuple[str, str]]:
        try:
            return parse_map_stream_trust_capabilities(header_value)
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc

    def client_map_stream_app_identity(
        build_header: str | None,
        git_sha_header: str | None,
        build_sha256_header: str | None,
    ) -> tuple[str | None, str | None, str | None]:
        try:
            identity = (
                parse_map_stream_app_build(build_header),
                parse_map_stream_app_git_sha(git_sha_header),
                parse_map_stream_app_build_sha256(build_sha256_header),
            )
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        if any(identity) and not all(identity):
            raise HTTPException(
                status_code=400,
                detail="map stream app identity headers are incomplete",
            )
        return identity

    def require_admin_token(authorization: str | None = Header(default=None)) -> None:
        if not admin_token:
            raise HTTPException(status_code=503, detail="admin API is disabled")
        if authorization is None or not secrets.compare_digest(authorization, f"Bearer {admin_token}"):
            raise HTTPException(status_code=401, detail="invalid admin token")

    def verify_registered_installation(
        installation_id: str | None,
        installation_token: str | None,
    ) -> str:
        if not isinstance(installation_id, str):
            raise HTTPException(
                status_code=401,
                detail="installation credential is required",
            )
        try:
            installation_store.verify(installation_id, installation_token)
        except InstallationCredentialError as exc:
            raise HTTPException(status_code=401, detail=str(exc)) from exc
        return installation_id

    @app.get("/healthz")
    def healthz() -> dict[str, Any]:
        return {
            "status": "ok",
            "deploymentChannel": deployment_channel,
            "generationProfilePolicySha256": generation_profile_policy.sha256,
            "topography": topography_source_policy.public_summary(
                generation_enabled=topography_generation_enabled(
                    generation_profile_policy, topography_source_policy, deployment_channel,
                ),
            ),
            "mapStreamRollout": map_stream_rollout.public_summary(),
            "preparationEstimates": estimate_coordinator.mode.value,
            "admissionPolicyVersion": admission_policy.policy_version,
            "appAttest": {
                "requiredForInstallation": True,
                "requiredForMapCreate": True,
                "challengeTtlSeconds": app_attest_store.challenge_ttl_seconds,
            },
            "catalog": catalog_status_from_environment(),
            "stravaIntegration": (
                "enabled" if strava_integration.config.enabled or strava_forwarding else "disabled"
            ),
            "routeElevation": route_elevation_service.public_summary(),
            "bicycleDetour": bicycle_detour_service.public_summary(),
            "bicycleRoute": bicycle_route_service.public_summary(),
        }

    @app.get("/v1/capabilities")
    def capabilities(
        clientInstallationId: str,
        response: Response,
        x_installation_token: str | None = Header(
            default=None,
            alias="X-Installation-Token",
        ),
    ) -> dict[str, Any]:
        installation_id = verify_registered_installation(
            clientInstallationId,
            x_installation_token,
        )
        response.headers["Cache-Control"] = "private, no-store"
        result = service.generation_capabilities(installation_id)
        strava_capability = strava_integration.capability()
        if strava_forwarding:
            assert strava_bridge is not None
            strava_capability["enabled"] = strava_bridge.permits_installation(installation_id)
        result["integrations"] = {
            "stravaRouteImport": strava_capability,
            "routeElevation": route_elevation_service.capability(),
            "bicycleDetour": bicycle_detour_service.capability(),
            "bicycleRoute": bicycle_route_service.capability(),
        }
        return result

    @app.post("/v1/route-elevation-profiles")
    def create_route_elevation_profile(
        request: Request,
        response: Response,
        payload: dict[str, Any],
        clientInstallationId: str,
        x_installation_token: str | None = Header(
            default=None,
            alias="X-Installation-Token",
        ),
    ) -> dict[str, Any]:
        installation_id = verify_registered_installation(
            clientInstallationId,
            x_installation_token,
        )
        if (
            route_elevation_requires_app_attest
            and app_attest_store.key_id_for_installation(installation_id) is None
        ):
            raise AppAttestError(
                "installation_attestation_required",
                "installation App Attest enrollment is required",
            )
        enforce_rate_limits(
            (route_elevation_ip_policy, client_ip(request)),
            (route_elevation_installation_hour_policy, installation_id),
            (route_elevation_installation_day_policy, installation_id),
        )
        response.headers["Cache-Control"] = "private, no-store"
        try:
            return route_elevation_service.create_profile(
                payload,
                installation_id=installation_id,
            )
        except RouteElevationRequestError as exc:
            raise HTTPException(
                status_code=400,
                detail={"code": exc.code, "message": str(exc)},
                headers={"Cache-Control": "private, no-store"},
            ) from exc
        except RouteElevationBusyError as exc:
            raise HTTPException(
                status_code=503,
                detail={
                    "code": "route_elevation_busy",
                    "message": "route elevation service is busy",
                },
                headers={
                    "Cache-Control": "private, no-store",
                    "Retry-After": str(exc.retry_after_seconds),
                },
            ) from exc

    @app.post("/v1/bicycle-detours")
    def create_bicycle_detour(
        request: Request,
        response: Response,
        payload: dict[str, Any],
        clientInstallationId: str,
        x_installation_token: str | None = Header(
            default=None,
            alias="X-Installation-Token",
        ),
    ) -> dict[str, Any]:
        """A temporary bicycle route from the rider back to a saved route.

        Called only after Apple MapKit had no cycling route for the request.
        Exactly two coordinates arrive (rider position, one rejoin point) and
        go to the internal Valhalla service; nothing is stored or logged.
        """
        installation_id = verify_registered_installation(
            clientInstallationId,
            x_installation_token,
        )
        if (
            bicycle_detour_requires_app_attest
            and app_attest_store.key_id_for_installation(installation_id) is None
        ):
            raise AppAttestError(
                "installation_attestation_required",
                "installation App Attest enrollment is required",
            )
        enforce_rate_limits(
            (bicycle_detour_ip_policy, client_ip(request)),
            (bicycle_detour_installation_hour_policy, installation_id),
            (bicycle_detour_installation_day_policy, installation_id),
        )
        response.headers["Cache-Control"] = "private, no-store"
        no_store = {"Cache-Control": "private, no-store"}
        try:
            return bicycle_detour_service.create_detour(payload)
        except BicycleDetourRequestError as exc:
            raise HTTPException(
                status_code=400,
                detail={"code": exc.code, "message": str(exc)},
                headers=no_store,
            ) from exc
        except BicycleDetourBusyError as exc:
            raise HTTPException(
                status_code=503,
                detail={"code": "bicycle_detour_busy", "message": "bicycle detour service is busy"},
                headers={**no_store, "Retry-After": str(exc.retry_after_seconds)},
            ) from exc
        except BicycleDetourUnavailableError as exc:
            raise HTTPException(
                status_code=503,
                detail={
                    "code": "bicycle_detour_unavailable",
                    "message": "bicycle routing is temporarily unavailable",
                },
                headers={**no_store, "Retry-After": str(exc.retry_after_seconds)},
            ) from exc

    @app.post("/v1/bicycle-routes")
    def create_bicycle_route(
        request: Request,
        response: Response,
        payload: dict[str, Any],
        clientInstallationId: str,
        x_installation_token: str | None = Header(
            default=None,
            alias="X-Installation-Token",
        ),
    ) -> dict[str, Any]:
        """One bicycle leg for Create a Route with a road, gravel or everyday profile.

        Exactly two coordinates arrive (leg origin and destination) and go to
        the internal Valhalla service; nothing is stored or logged.
        """
        installation_id = verify_registered_installation(
            clientInstallationId,
            x_installation_token,
        )
        if (
            bicycle_route_requires_app_attest
            and app_attest_store.key_id_for_installation(installation_id) is None
        ):
            raise AppAttestError(
                "installation_attestation_required",
                "installation App Attest enrollment is required",
            )
        enforce_rate_limits(
            (bicycle_route_ip_policy, client_ip(request)),
            (bicycle_route_installation_hour_policy, installation_id),
            (bicycle_route_installation_day_policy, installation_id),
        )
        response.headers["Cache-Control"] = "private, no-store"
        no_store = {"Cache-Control": "private, no-store"}
        try:
            return bicycle_route_service.create_route(payload)
        except BicycleRouteRequestError as exc:
            raise HTTPException(
                status_code=400,
                detail={"code": exc.code, "message": str(exc)},
                headers=no_store,
            ) from exc
        except BicycleRouteBusyError as exc:
            raise HTTPException(
                status_code=503,
                detail={"code": "bicycle_route_busy", "message": "bicycle route service is busy"},
                headers={**no_store, "Retry-After": str(exc.retry_after_seconds)},
            ) from exc
        except BicycleRouteUnavailableError as exc:
            raise HTTPException(
                status_code=503,
                detail={
                    "code": "bicycle_route_unavailable",
                    "message": "bicycle routing is temporarily unavailable",
                },
                headers={**no_store, "Retry-After": str(exc.retry_after_seconds)},
            ) from exc

    @app.get("/v1/admin/maps", dependencies=[Depends(require_admin_token)])
    def admin_maps(includeUndownloaded: bool = False) -> dict[str, Any]:
        return map_inventory(
            service.store.list(),
            pseudonym_secret=installation_secret or download_secret,
            include_undownloaded=includeUndownloaded,
        )

    @app.get("/v1/admin/fulfillment-maps", dependencies=[Depends(require_admin_token)])
    def admin_fulfillment_maps() -> dict[str, Any]:
        return fulfillment_maps(service.store.list())

    @app.post("/v1/admin/fulfillment-maps/{preset_id}", dependencies=[Depends(require_admin_token)])
    def admin_queue_fulfillment_map(preset_id: str) -> dict[str, Any]:
        try:
            return queue_fulfillment_map(service, preset_id)
        except KeyError as exc:
            raise HTTPException(status_code=404, detail="Unknown city preset.") from exc
        except AdmissionCapacityError as exc:
            raise HTTPException(
                status_code=exc.status_code,
                detail=exc.response_detail(),
                headers={"Retry-After": str(exc.retry_after_seconds)},
            ) from exc
        except ValueError as exc:
            raise HTTPException(status_code=400, detail="The city preset could not be queued.") from exc
        except RuntimeError as exc:
            raise HTTPException(status_code=503, detail="Map jobs are temporarily unavailable.") from exc

    @app.get("/v1/admin/map-inventory", dependencies=[Depends(require_admin_token)])
    def admin_map_inventory(checkUpstream: bool = False) -> dict[str, Any]:
        return production_inventory(
            service.store.list(),
            source_cache,
            service.source_index.regions,
            check_upstream=checkUpstream,
            source_operations=source_operations,
        )

    @app.post(
        "/v1/admin/map-inventory/sources/{source_id}/{operation}",
        dependencies=[Depends(require_admin_token)],
    )
    def admin_operate_on_source(
        source_id: str,
        operation: Literal["update", "delete"],
        background_tasks: BackgroundTasks,
        revision: str = Query(pattern=r"^[0-9a-f]{1,32}-[0-9a-f]{1,32}-[0-9a-f]{1,32}$"),
    ) -> dict[str, str]:
        try:
            if operation == "delete":
                source_operations.delete(source_id, revision)
                return {"status": "deleted"}
            region = source_operations.begin_update(source_id, revision)
            background_tasks.add_task(source_operations.refresh, region, revision)
            return {"status": "updating"}
        except SourceOperationConflict as exc:
            raise HTTPException(status_code=409, detail=str(exc)) from exc
        except SourceCacheError as exc:
            raise HTTPException(status_code=409, detail="The cached extract is busy. Try again.") from exc
        except (OSError, ValueError) as exc:
            raise HTTPException(status_code=503, detail="The cached extract is temporarily unavailable.") from exc

    @app.get(
        "/v1/admin/map-inventory/zips/{job_id}",
        dependencies=[Depends(require_admin_token)],
    )
    def admin_operator_zip(job_id: str, response: Response) -> dict[str, str]:
        try:
            job = service.get_job(job_id)
        except (KeyError, ValueError) as exc:
            raise HTTPException(status_code=404, detail="Map ZIP not available.") from exc
        artifact = operator_zip(job)
        if artifact is None:
            raise HTTPException(status_code=404, detail="Map ZIP not available.")
        url = artifact_store.create_download_url(
            artifact.object_key, expires_in_seconds=300,
            filename=artifact.filename, media_type=artifact.media_type,
        )
        if url is None:
            if artifact_store.local_path(artifact.object_key) is None:
                raise HTTPException(status_code=404, detail="Map ZIP file not available.")
            signed = download_signer.sign(job.map_id, artifact.object_key, ttl_seconds=300)
            url = (
                f"/v1/map-packs/{job.map_id}/artifacts/{artifact.format}/download"
                f"?jobId={job.job_id}&{signed.query()}"
            )
        response.headers["Cache-Control"] = "private, no-store"
        return {"url": url}

    @app.get(
        "/v1/admin/building-plans/{parent_job_id}",
        dependencies=[Depends(require_admin_token)],
    )
    def admin_building_plan(
        parent_job_id: str,
        limit: int = 100,
        offset: int = 0,
    ) -> dict[str, Any]:
        plan = building_task_store.get_plan(parent_job_id)
        if plan is None:
            raise HTTPException(status_code=404, detail="building plan not found")
        try:
            page = building_task_store.diagnostic_page(
                parent_job_id,
                limit=limit,
                offset=offset,
            )
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        return {
            "plan": plan,
            "progress": building_task_store.progress(parent_job_id),
            "page": {
                key: page[key]
                for key in ("limit", "offset", "counts", "hasMore")
            },
            "tasks": [asdict(task) for task in page["tasks"]],
            "workloadReceipts": list(page["workloadReceipts"]),
            "receipts": list(page["receipts"]),
            "attempts": list(page["attempts"]),
            "resourceModel": building_task_store.resource_model_summary(parent_job_id),
            "resourceReservations": list(page["resourceReservations"]),
            "parentPhaseReservations": list(page["parentPhaseReservations"]),
        }

    @app.get(
        "/v1/admin/building-plans/{parent_job_id}/alerts",
        dependencies=[Depends(require_admin_token)],
    )
    def admin_building_plan_alerts(
        parent_job_id: str,
        limit: int = 100,
        offset: int = 0,
    ) -> dict[str, Any]:
        if building_task_store.get_plan(parent_job_id) is None:
            raise HTTPException(status_code=404, detail="building plan not found")
        try:
            return building_plan_alerts(
                building_task_store,
                parent_job_id,
                limit=limit,
                offset=offset,
            )
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc

    @app.get(
        "/v1/admin/map-monitoring",
        dependencies=[Depends(require_admin_token)],
    )
    def admin_map_monitoring(windowHours: int = 168) -> dict[str, Any]:
        if isinstance(windowHours, bool) or not 1 <= windowHours <= 24 * 365:
            raise HTTPException(
                status_code=400,
                detail="windowHours must be between 1 and 8760",
            )
        try:
            return monitoring_store.summary(window_hours=windowHours)
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        except Exception as exc:
            raise HTTPException(
                status_code=503,
                detail="map monitoring is temporarily unavailable",
            ) from exc

    @app.post("/v1/installations/app-attest/challenges")
    def create_app_attest_challenge(
        request: Request,
        response: Response,
        payload: dict[str, Any],
        x_installation_token: str | None = Header(
            default=None,
            alias="X-Installation-Token",
        ),
    ) -> dict[str, Any]:
        if set(payload) - {"purpose", "clientInstallationId"}:
            raise HTTPException(
                status_code=400,
                detail={
                    "code": "app_attest_invalid_challenge_request",
                    "message": "App Attest challenge request is invalid",
                },
            )
        purpose = payload.get("purpose")
        installation_id = payload.get("clientInstallationId")
        if purpose == APP_ATTEST_ATTESTATION_PURPOSE:
            if installation_id is None and x_installation_token is None:
                enforce_rate_limits((installation_issue_policy, client_ip(request)))
                challenge = app_attest_store.issue_challenge(purpose=purpose)
            elif installation_id is not None and x_installation_token is not None:
                registered_installation_id = verify_registered_installation(
                    installation_id,
                    x_installation_token,
                )
                enforce_rate_limits(
                    (app_attest_rotation_ip_policy, client_ip(request)),
                    (
                        app_attest_rotation_installation_policy,
                        registered_installation_id,
                    ),
                )
                challenge = app_attest_store.issue_challenge(
                    purpose=purpose,
                    installation_id=registered_installation_id,
                )
            else:
                raise HTTPException(
                    status_code=400,
                    detail={
                        "code": "app_attest_invalid_challenge_request",
                        "message": "App Attest enrollment challenge is invalid",
                    },
                )
        elif purpose == APP_ATTEST_MAP_CREATE_PURPOSE:
            registered_installation_id = verify_registered_installation(
                installation_id,
                x_installation_token,
            )
            challenge = app_attest_store.issue_challenge(
                purpose=purpose,
                installation_id=registered_installation_id,
            )
        else:
            raise HTTPException(
                status_code=400,
                detail={
                    "code": "app_attest_invalid_purpose",
                    "message": "App Attest purpose is invalid",
                },
            )
        response.headers["Cache-Control"] = "private, no-store"
        return challenge.public_dict()

    @app.post("/v1/installations")
    def create_installation(
        request: Request,
        response: Response,
        payload: dict[str, Any] | None = None,
        clientInstallationId: str | None = None,
        x_installation_token: str | None = Header(
            default=None,
            alias="X-Installation-Token",
        ),
    ) -> dict[str, Any]:
        installation_id = token = None
        authenticated_existing_installation = clientInstallationId is not None
        if clientInstallationId is not None:
            try:
                installation_id, token = installation_store.refresh(
                    clientInstallationId, x_installation_token,
                )
            except InstallationCredentialError as exc:
                raise HTTPException(status_code=401, detail=str(exc)) from exc
        if clientInstallationId is None or (isinstance(payload, dict) and set(payload) == {"appAttest"}):
            del request
            if not isinstance(payload, dict) or set(payload) != {"appAttest"}:
                raise AppAttestError(
                    "installation_attestation_required",
                    "installation App Attest enrollment is required",
                )
            attestation = payload["appAttest"]
            required_attestation_fields = {
                "challengeId",
                "keyId",
                "attestationObject",
                "appBuild",
            }
            if not isinstance(attestation, dict) or not (
                required_attestation_fields <= set(attestation)
                and set(attestation) <= required_attestation_fields | {"previousKeyId"}
            ):
                raise AppAttestError(
                    "app_attest_invalid_attestation",
                    "App Attest enrollment is invalid",
                )
            challenge_id = attestation["challengeId"]
            key_id = attestation["keyId"]
            app_build = attestation["appBuild"]
            previous_key_id = attestation.get("previousKeyId")
            if not all(isinstance(value, str) for value in (
                challenge_id,
                key_id,
                app_build,
            )) or (
                previous_key_id is not None
                and not isinstance(previous_key_id, str)
            ):
                raise AppAttestError(
                    "app_attest_invalid_attestation",
                    "App Attest enrollment is invalid",
                )
            attestation_object = decode_base64(
                attestation["attestationObject"],
                field="App Attest object",
                maximum_bytes=APP_ATTEST_MAX_OBJECT_BYTES,
            )
            current_key_id: str | None = None
            if installation_id is None:
                if previous_key_id is not None:
                    raise AppAttestError(
                        "app_attest_invalid_attestation",
                        "App Attest enrollment is invalid",
                    )
                installation_id, token = installation_store.issue()
            else:
                current_key_id = app_attest_store.key_id_for_installation(
                    installation_id
                )
                if current_key_id is None and previous_key_id is not None:
                    raise AppAttestError(
                        "app_attest_key_mismatch",
                        "installation App Attest key changed",
                    )
                if current_key_id is not None and previous_key_id != current_key_id:
                    raise AppAttestError(
                        "app_attest_key_mismatch",
                        "installation App Attest key changed",
                    )
            app_attest_store.enroll(
                installation_id=installation_id,
                challenge_id=challenge_id,
                key_id=key_id,
                attestation_object=attestation_object,
                app_build=app_build,
                replacing_key_id=previous_key_id,
                challenge_installation_id=(
                    installation_id
                    if authenticated_existing_installation
                    else None
                ),
                # Released clients used an anonymous attestation challenge for
                # the one-time migration of an authenticated installation.
                # Continue accepting that shape only while the server has no
                # binding; updated clients use the scoped challenge instead.
                allow_unbound_challenge=(
                    authenticated_existing_installation
                    and current_key_id is None
                ),
            )
        else:
            if payload is not None and payload != {}:
                raise HTTPException(status_code=400, detail="refresh body is not allowed")
            key_id = app_attest_store.key_id_for_installation(installation_id)
            if key_id is None:
                raise AppAttestError(
                    "installation_attestation_required",
                    "installation App Attest enrollment is required",
                )
        response.headers["Cache-Control"] = "private, no-store"
        result = {
            "clientInstallationId": installation_id,
            "clientInstallationToken": token,
            "appAttestKeyId": key_id,
        }
        return result

    @app.exception_handler(KomootError)
    async def komoot_error(request: Request, exc: KomootError):
        return JSONResponse({"detail": str(exc)}, status_code=exc.status,
                            headers={"Cache-Control": "private, no-store"})

    def komoot_caller(clientInstallationId: str, x_installation_token: str | None = Header(default=None)):
        installation = verify_registered_installation(clientInstallationId, x_installation_token)
        enforce_rate_limits((komoot_limit, installation))
        return installation

    @app.post("/v1/integrations/komoot/routes/import")
    def import_komoot_route(payload: dict, installation: str = Depends(komoot_caller)):
        enforce_rate_limits((komoot_import_limit, installation))
        route, token = tour_link(payload.get("link"))
        gpx = komoot_catalog.find(route, token)
        if gpx is None:
            gpx = komoot_partner.download(installation, route, token)
        return Response(gpx, media_type="application/gpx+xml", headers={
            "Cache-Control": "private, no-store",
            "Content-Disposition": f'attachment; filename="Komoot-{route}.gpx"',
        })

    @app.post("/v1/integrations/komoot/connection/start")
    def start_komoot_connection(installation: str = Depends(komoot_caller)):
        enforce_rate_limits((komoot_start_limit, installation))
        return JSONResponse(komoot_partner.start(installation), headers={"Cache-Control": "no-store"})

    @app.post("/v1/integrations/komoot/connection/poll")
    def poll_komoot_connection(installation: str = Depends(komoot_caller)):
        connected = komoot_partner.poll(installation)
        return JSONResponse({"connected": connected}, headers={"Cache-Control": "no-store"})

    @app.get("/v1/integrations/komoot/connection")
    def komoot_connection(installation: str = Depends(komoot_caller)):
        connected = False
        if komoot_partner.cipher:
            with komoot_partner.record(installation) as (state, _):
                connected = "grant" in state
        return JSONResponse({"connected": connected}, headers={"Cache-Control": "no-store"})

    @app.delete("/v1/integrations/komoot/connection", status_code=204)
    def remove_komoot_connection(installation: str = Depends(komoot_caller)):
        komoot_partner.disconnect(installation)
        return Response(status_code=204)

    def verify_strava_caller(
        request: Request, installation_id: str, installation_token: str | None
    ) -> tuple[str, bool]:
        bridge_headers = request.headers.getlist(DEVELOPMENT_HEADER)
        if bridge_headers:
            if strava_bridge is not None and strava_bridge.authorizes_forward(
                installation_id, bridge_headers
            ):
                return installation_id, True
            raise StravaIntegrationError("strava_route_unavailable", status_code=404)
        installation_id = verify_registered_installation(installation_id, installation_token)
        if strava_forwarding:
            assert strava_bridge is not None
            if not strava_bridge.permits_installation(installation_id):
                raise StravaIntegrationError("strava_route_unavailable", status_code=404)
        return installation_id, False

    def forward_strava_request(
        request: Request,
        installation_id: str,
        *,
        page: int | None = None,
        purpose: str | None = None,
        session_id: str | None = None,
        confirmation: str | None = None,
        authorization_id: str | None = None,
        body: bytes | None = None,
    ) -> Response:
        assert strava_bridge is not None and strava_forwarding
        reply = strava_bridge.forward(
            request.method, request.url.path, installation_id=installation_id, page=page,
            purpose=purpose, session_id=session_id, confirmation=confirmation,
            authorization_id=authorization_id, body=body,
        )
        headers = {"Cache-Control": "private, no-store"}
        for name in (
            "content-type",
            "retry-after",
            "x-bicino-route-provider",
            "x-bicino-external-route-id",
            "x-bicino-fetched-at",
            "x-bicino-delete-after",
        ):
            if name in reply.headers:
                headers[name] = reply.headers[name]
        return Response(content=reply.body, status_code=reply.status_code, headers=headers)

    @app.post("/v1/integrations/strava/oauth/start", response_model=None)
    def start_strava_oauth(
        request: Request,
        response: Response,
        clientInstallationId: str,
        # Absent from apps released before ride upload, which accept only the
        # two route scopes in the authorization URL. ``connect`` is the one
        # sign-in of the apps that ask for route import and upload together.
        purpose: Literal["routeImport", "rideUpload", "connect"] | None = None,
        x_installation_token: str | None = Header(
            default=None,
            alias="X-Installation-Token",
        ),
    ) -> Response | dict[str, str]:
        installation_id, development = verify_strava_caller(
            request, clientInstallationId, x_installation_token
        )
        enforce_rate_limits(
            (strava_oauth_start_ip_policy, client_ip(request)),
            (strava_oauth_start_installation_policy, installation_id),
        )
        if strava_forwarding:
            return forward_strava_request(request, installation_id, purpose=purpose)
        started = strava_integration.start_oauth(
            installation_id, development=development, purpose=purpose,
        )
        response.headers["Cache-Control"] = "private, no-store"
        return {
            "sessionId": started.session_id,
            "appAuthorizationUrl": started.app_authorization_url,
            "webAuthorizationUrl": started.web_authorization_url,
            "callbackScheme": started.callback_scheme,
            "expiresAt": started.expires_at,
        }

    @app.get("/v1/integrations/strava/oauth/callback")
    def complete_strava_oauth(request: Request) -> HTMLResponse:
        if strava_forwarding:
            raise StravaIntegrationError("strava_route_unavailable", status_code=404)
        allowed = {"state", "code", "scope", "error", "error_description"}
        unexpected = set(request.query_params.keys()).difference(allowed)

        def single(name: str, maximum_length: int) -> str | None:
            values = request.query_params.getlist(name)
            if len(values) > 1:
                return None
            if not values:
                return ""
            value = values[0]
            return value if len(value) <= maximum_length else None

        state = single("state", 256)
        code = single("code", 512)
        scope = single("scope", 256)
        error = single("error", 128)
        error_description = single("error_description", 512)
        malformed = (
            bool(unexpected)
            or state in {None, ""}
            or code is None
            or scope is None
            or error is None
            or error_description is None
            or (bool(code) == bool(error))
            or (bool(code) and not scope)
        )
        if malformed:
            result = None
        else:
            assert state is not None
            result = strava_integration.complete_oauth(
                state=state,
                code=code or None,
                scope=scope or None,
                denied=bool(error),
            )
        session_id = result.session_id if result is not None else None
        result_code = result.result if result is not None else "invalid"
        query: dict[str, str] = {"result": result_code}
        if session_id is not None:
            query["sessionId"] = session_id
        if result is not None and result.confirmation is not None:
            # Only a held sign-in carries this. Apps released before it reject
            # the parameter, and their sign-ins are never held.
            query["confirmation"] = result.confirmation
        return_scheme = result.return_scheme if result is not None else None
        return_url = (
            f"{return_scheme or strava_integration.config.return_scheme}://strava/oauth-complete?"
            f"{urlencode(query)}"
        )
        escaped_url = html.escape(return_url, quote=True)
        escaped_result = html.escape(result_code)
        document = (
            "<!doctype html><html><head><meta charset=\"utf-8\">"
            "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">"
            f"<meta http-equiv=\"refresh\" content=\"0;url={escaped_url}\">"
            "<title>Return to Bicino</title></head><body>"
            f"<p>Strava authorization: {escaped_result}.</p>"
            f"<p><a href=\"{escaped_url}\">Return to Bicino</a></p>"
            "</body></html>"
        )
        return HTMLResponse(
            content=document,
            status_code=200,
            headers={
                "Cache-Control": "no-store",
                "Content-Security-Policy": (
                    "default-src 'none'; base-uri 'none'; form-action 'none'"
                ),
                "Referrer-Policy": "no-referrer",
            },
        )

    @app.get("/v1/integrations/strava/connection", response_model=None)
    def strava_connection_status(
        request: Request,
        response: Response,
        clientInstallationId: str,
        # The authorization the phone last knew, to learn what became of it.
        authorizationId: str | None = Query(
            default=None, pattern=STRAVA_AUTHORIZATION_ID_PATTERN.pattern,
        ),
        x_installation_token: str | None = Header(
            default=None,
            alias="X-Installation-Token",
        ),
    ) -> Response | dict[str, object]:
        installation_id, development = verify_strava_caller(
            request, clientInstallationId, x_installation_token
        )
        response.headers["Cache-Control"] = "private, no-store"
        if strava_forwarding:
            return forward_strava_request(
                request, installation_id, authorization_id=authorizationId,
            )
        return strava_integration.connection_status(
            installation_id, development=development, authorization_id=authorizationId,
        )

    @app.post("/v1/integrations/strava/oauth/confirm", response_model=None)
    def confirm_strava_sign_in(
        request: Request,
        response: Response,
        clientInstallationId: str,
        # Checked only after the caller is authenticated.
        sessionId: str = "",
        x_installation_token: str | None = Header(
            default=None,
            alias="X-Installation-Token",
        ),
    ) -> Response | dict[str, object]:
        # Strava's redirect ends in whichever browser opened the sign-in link.
        # A held sign-in takes effect only when the app that began it presents
        # the value that browser's return carried, so a link opened by someone
        # else gives this installation nothing and changes nothing for them.
        installation_id, development = verify_strava_caller(
            request, clientInstallationId, x_installation_token
        )
        enforce_rate_limits(
            (strava_sign_in_confirmation_ip_policy, client_ip(request)),
            (strava_sign_in_confirmation_installation_policy, installation_id),
        )
        response.headers["Cache-Control"] = "private, no-store"
        presented = request.headers.getlist(STRAVA_SIGN_IN_CONFIRMATION_HEADER)
        confirmation = presented[0] if len(presented) == 1 else ""
        if strava_forwarding:
            return forward_strava_request(
                request, installation_id,
                session_id=sessionId, confirmation=confirmation,
            )
        return strava_integration.confirm_sign_in(
            installation_id,
            session_id=sessionId,
            confirmation=confirmation,
            development=development,
        )

    @app.post("/v1/integrations/strava/activity-upload-token", response_model=None)
    def issue_strava_activity_upload_token(
        request: Request,
        response: Response,
        clientInstallationId: str,
        x_installation_token: str | None = Header(
            default=None,
            alias="X-Installation-Token",
        ),
    ) -> Response | dict[str, str]:
        # The app sends the ride straight to Strava. This hands it the rider's
        # own short-lived access token; the ride itself never reaches us.
        installation_id, development = verify_strava_caller(
            request, clientInstallationId, x_installation_token
        )
        enforce_rate_limits(
            (strava_upload_token_ip_policy, client_ip(request)),
            (strava_upload_token_installation_policy, installation_id),
        )
        response.headers["Cache-Control"] = "private, no-store"
        if strava_forwarding:
            return forward_strava_request(request, installation_id)
        token = strava_integration.activity_upload_token(
            installation_id, development=development,
        )
        return {
            "tokenType": "Bearer",
            "accessToken": token.access_token,
            "expiresAt": token.expires_at,
        }

    def strava_ride_caller(
        request: Request, client_installation_id: str, installation_token: str | None,
    ) -> tuple[str, bool]:
        installation_id, development = verify_strava_caller(
            request, client_installation_id, installation_token
        )
        enforce_rate_limits(
            (strava_ride_ip_policy, client_ip(request)),
            (strava_ride_installation_policy, installation_id),
        )
        return installation_id, development

    @app.post("/v1/integrations/strava/rides/send-requests", response_model=None)
    def request_strava_ride_send(
        request: Request,
        response: Response,
        clientInstallationId: str,
        request_body: bytes = Depends(captured_request_body),
        x_installation_token: str | None = Header(
            default=None,
            alias="X-Installation-Token",
        ),
    ) -> Response | dict[str, object]:
        # Whether this phone may send this ride to Strava now. Only the ride's
        # workout ID, start and end reach the server, never the ride.
        installation_id, development = strava_ride_caller(
            request, clientInstallationId, x_installation_token
        )
        response.headers["Cache-Control"] = "private, no-store"
        parsed = parse_send_request(request_body, now=time.time())
        if strava_forwarding:
            return forward_strava_request(request, installation_id, body=request_body)
        return strava_rides.send_request(installation_id, parsed, development=development)

    @app.post("/v1/integrations/strava/rides/reports", response_model=None)
    def report_strava_ride_send(
        request: Request,
        response: Response,
        clientInstallationId: str,
        request_body: bytes = Depends(captured_request_body),
        x_installation_token: str | None = Header(
            default=None,
            alias="X-Installation-Token",
        ),
    ) -> Response | dict[str, object]:
        installation_id, development = strava_ride_caller(
            request, clientInstallationId, x_installation_token
        )
        response.headers["Cache-Control"] = "private, no-store"
        parsed = parse_report(request_body)
        if strava_forwarding:
            return forward_strava_request(request, installation_id, body=request_body)
        return strava_rides.report(installation_id, parsed, development=development)

    @app.post("/v1/integrations/strava/rides/states", response_model=None)
    def read_strava_ride_states(
        request: Request,
        response: Response,
        clientInstallationId: str,
        request_body: bytes = Depends(captured_request_body),
        x_installation_token: str | None = Header(
            default=None,
            alias="X-Installation-Token",
        ),
    ) -> Response | dict[str, object]:
        installation_id, development = strava_ride_caller(
            request, clientInstallationId, x_installation_token
        )
        response.headers["Cache-Control"] = "private, no-store"
        authorization_id, queries, look = parse_ride_states(request_body, now=time.time())
        if strava_forwarding:
            return forward_strava_request(request, installation_id, body=request_body)
        states = strava_rides.ride_states(
            installation_id, authorization_id, queries, development=development,
        )
        if look and states["authorizationId"] == authorization_id:
            # The rider's rides section is on screen: look again at old claims.
            strava_events.request_looks(authorization_id)
        return states

    @app.get("/v1/integrations/strava/events/{secret}", response_model=None)
    def verify_strava_event_subscription(
        secret: str,
        hub_mode: str | None = Query(default=None, alias="hub.mode"),
        hub_verify_token: str | None = Query(default=None, alias="hub.verify_token"),
        hub_challenge: str | None = Query(default=None, alias="hub.challenge"),
    ) -> dict[str, str]:
        if not strava_events.config.matches_path(secret):
            raise HTTPException(status_code=404, detail="Not Found")
        return strava_events.verify_subscription(hub_mode, hub_verify_token, hub_challenge)

    @app.post("/v1/integrations/strava/events/{secret}", response_model=None)
    def receive_strava_event(
        secret: str,
        request_body: bytes = Depends(captured_request_body),
    ) -> dict[str, bool]:
        # Strava retries only a non-200, and events are prompts, not proof:
        # every event at the right address is answered at once, used or not.
        if not strava_events.config.matches_path(secret):
            raise HTTPException(status_code=404, detail="Not Found")
        try:
            strava_events.receive(request_body)
        except Exception:  # noqa: BLE001 - the reads settle what an event would
            _LOGGER.warning("Strava event not taken")
        return {"received": True}

    @app.delete("/v1/integrations/strava/connection", response_model=None)
    def disconnect_strava(
        request: Request,
        response: Response,
        clientInstallationId: str,
        x_installation_token: str | None = Header(
            default=None,
            alias="X-Installation-Token",
        ),
    ) -> Response | dict[str, object]:
        installation_id, development = verify_strava_caller(
            request, clientInstallationId, x_installation_token
        )
        enforce_rate_limits(
            (strava_disconnect_ip_policy, client_ip(request)),
        )
        response.headers["Cache-Control"] = "private, no-store"
        if strava_forwarding:
            return forward_strava_request(request, installation_id)
        return strava_integration.disconnect(installation_id, development=development)

    @app.delete("/v1/integrations/strava/connection/bound", response_model=None)
    def disconnect_bound_strava(
        request: Request,
        response: Response,
        clientInstallationId: str,
        authorizationId: str = Query(pattern=STRAVA_AUTHORIZATION_ID_PATTERN.pattern),
        x_installation_token: str | None = Header(
            default=None,
            alias="X-Installation-Token",
        ),
    ) -> Response | dict[str, object]:
        installation_id, development = verify_strava_caller(
            request, clientInstallationId, x_installation_token
        )
        enforce_rate_limits(
            (strava_disconnect_ip_policy, client_ip(request)),
        )
        response.headers["Cache-Control"] = "private, no-store"
        if strava_forwarding:
            return forward_strava_request(
                request, installation_id, authorization_id=authorizationId,
            )
        return strava_integration.disconnect_bound(
            installation_id, authorizationId, development=development,
        )

    @app.delete("/v1/integrations/strava/authorization", response_model=None)
    def disconnect_strava_everywhere(
        request: Request,
        response: Response,
        clientInstallationId: str,
        x_installation_token: str | None = Header(
            default=None,
            alias="X-Installation-Token",
        ),
    ) -> Response | dict[str, object]:
        # Ends the rider's Strava connection on every phone and deletes it.
        installation_id, development = verify_strava_caller(
            request, clientInstallationId, x_installation_token
        )
        enforce_rate_limits(
            (strava_disconnect_ip_policy, client_ip(request)),
        )
        response.headers["Cache-Control"] = "private, no-store"
        if strava_forwarding:
            return forward_strava_request(request, installation_id)
        return strava_integration.disconnect_everywhere(
            installation_id, development=development,
        )

    @app.get("/v1/integrations/strava/profile", response_model=None)
    def strava_athlete_profile(
        request: Request,
        response: Response,
        clientInstallationId: str,
        authorizationId: str = "",
        x_installation_token: str | None = Header(default=None, alias="X-Installation-Token"),
    ) -> Response | dict[str, object]:
        installation_id, development = verify_strava_caller(
            request, clientInstallationId, x_installation_token
        )
        if STRAVA_AUTHORIZATION_ID_PATTERN.fullmatch(authorizationId) is None:
            raise StravaIntegrationError("strava_not_connected", status_code=409)
        enforce_rate_limits(
            (strava_route_list_ip_policy, client_ip(request)),
            (strava_route_list_installation_policy, installation_id),
        )
        if strava_forwarding:
            return forward_strava_request(request, installation_id, authorization_id=authorizationId)
        response.headers["Cache-Control"] = "private, no-store"
        return strava_integration.athlete_profile(
            installation_id, authorizationId, development=development,
        )

    @app.get("/v1/integrations/strava/routes", response_model=None)
    def list_strava_athlete_routes(
        request: Request,
        response: Response,
        clientInstallationId: str,
        page: int = Query(default=1, ge=1, le=100),
        x_installation_token: str | None = Header(
            default=None,
            alias="X-Installation-Token",
        ),
    ) -> Response | dict[str, object]:
        installation_id, development = verify_strava_caller(
            request, clientInstallationId, x_installation_token
        )
        enforce_rate_limits(
            (strava_route_list_ip_policy, client_ip(request)),
            (strava_route_list_installation_policy, installation_id),
        )
        if strava_forwarding:
            return forward_strava_request(request, installation_id, page=page)
        route_page = strava_integration.athlete_routes(
            installation_id, page=page, development=development
        )
        response.headers["Cache-Control"] = "private, no-store"
        return {
            "page": route_page.page,
            "nextPage": route_page.next_page,
            "routes": [
                {
                    "routeId": route.route_id,
                    "name": route.name,
                    "distanceMeters": route.distance_meters,
                    "elevationGainMeters": route.elevation_gain_meters,
                    "type": route.route_kind,
                }
                for route in route_page.routes
            ],
        }

    @app.post("/v1/integrations/strava/routes/{route_id}/gpx")
    def fetch_strava_route_gpx(
        route_id: str,
        request: Request,
        clientInstallationId: str,
        x_installation_token: str | None = Header(
            default=None,
            alias="X-Installation-Token",
        ),
    ) -> Response:
        installation_id, development = verify_strava_caller(
            request, clientInstallationId, x_installation_token
        )
        enforce_rate_limits(
            (strava_route_import_ip_policy, client_ip(request)),
            (strava_route_import_installation_policy, installation_id),
        )
        if strava_forwarding:
            return forward_strava_request(request, installation_id)
        download = strava_integration.fetch_route(
            installation_id, route_id, development=development
        )
        return Response(
            content=download.gpx,
            media_type="application/gpx+xml",
            headers={
                "Cache-Control": "private, no-store",
                "X-Bicino-Route-Provider": "strava.route",
                "X-Bicino-External-Route-ID": download.route_id,
                "X-Bicino-Fetched-At": download.fetched_at,
                "X-Bicino-Delete-After": download.delete_after,
            },
        )

    @app.post("/v1/integrations/strava/routes/{route_id}/validate", response_model=None)
    def validate_strava_route(
        route_id: str,
        request: Request,
        response: Response,
        clientInstallationId: str,
        x_installation_token: str | None = Header(
            default=None,
            alias="X-Installation-Token",
        ),
    ) -> Response | dict[str, object]:
        installation_id, development = verify_strava_caller(
            request, clientInstallationId, x_installation_token
        )
        enforce_rate_limits(
            (strava_route_validation_ip_policy, client_ip(request)),
            (strava_route_validation_installation_policy, installation_id),
        )
        if strava_forwarding:
            return forward_strava_request(request, installation_id)
        validation = strava_integration.validate_route(
            installation_id, route_id, development=development
        )
        response.headers["Cache-Control"] = "private, no-store"
        return {
            "available": True,
            "checkedAt": validation.checked_at,
        }

    @app.get("/v1/source-regions")
    def source_regions(includeDynamic: bool = False) -> dict[str, Any]:
        try:
            return service.source_index.to_dict(include_dynamic=includeDynamic)
        except ValueError as exc:
            raise HTTPException(status_code=502, detail=str(exc)) from exc

    @app.post("/v1/map-jobs")
    def create_map_job(
        request: Request,
        payload: dict[str, Any],
        request_body: bytes = Depends(captured_request_body),
        x_installation_token: str | None = Header(
            default=None,
            alias="X-Installation-Token",
        ),
        x_map_stream_trust: str | None = Header(
            default=None,
            alias="X-Map-Stream-Trust",
        ),
        x_map_stream_app_build: str | None = Header(
            default=None,
            alias="X-Map-Stream-App-Build",
        ),
        x_map_stream_app_git_sha: str | None = Header(
            default=None,
            alias="X-Map-Stream-App-Git-Sha",
        ),
        x_map_stream_app_build_sha256: str | None = Header(
            default=None,
            alias="X-Map-Stream-App-Build-Sha256",
        ),
        x_map_stream_reader_contract: Literal["1"] | None = Header(
            default=None,
            alias="X-Map-Stream-Reader-Contract",
        ),
        x_app_attest_challenge_id: str | None = Header(
            default=None,
            alias="X-App-Attest-Challenge-Id",
        ),
        x_app_attest_key_id: str | None = Header(
            default=None,
            alias="X-App-Attest-Key-Id",
        ),
        x_app_attest_assertion: str | None = Header(
            default=None,
            alias="X-App-Attest-Assertion",
        ),
        x_app_attest_app_build: str | None = Header(
            default=None,
            alias="X-App-Attest-App-Build",
        ),
    ) -> dict[str, Any]:
        try:
            trust_capabilities = client_map_stream_trust_capabilities(x_map_stream_trust)
            app_build, app_git_sha, app_build_sha256 = client_map_stream_app_identity(
                x_map_stream_app_build,
                x_map_stream_app_git_sha,
                x_map_stream_app_build_sha256,
            )
            registered_installation_id = verify_registered_installation(
                payload.get("clientInstallationId"),
                x_installation_token,
            )
            client_installation_id, client_request_id, _ = (
                service.resolve_client_request(payload)
            )
            with service.lock_client_request(
                client_installation_id,
                client_request_id,
            ):
                _, _, existing = service.resolve_client_request(payload)
                if existing is not None:
                    return public_job(
                        existing,
                        registered_installation_id,
                        trust_capabilities,
                        app_build,
                        app_git_sha,
                        app_build_sha256,
                        reader_contract=x_map_stream_reader_contract,
                    )
                if not all(
                    isinstance(value, str) and value
                    for value in (
                        x_app_attest_challenge_id,
                        x_app_attest_key_id,
                        x_app_attest_assertion,
                        x_app_attest_app_build,
                    )
                ):
                    raise AppAttestError(
                        "app_attest_assertion_required",
                        "a fresh App Attest assertion is required for map creation",
                    )
                assertion_object = decode_base64(
                    x_app_attest_assertion,
                    field="App Attest assertion",
                    maximum_bytes=APP_ATTEST_MAX_ASSERTION_BYTES,
                )
                app_attest_store.verify_map_create_assertion(
                    installation_id=registered_installation_id,
                    challenge_id=x_app_attest_challenge_id,
                    key_id=x_app_attest_key_id,
                    assertion_object=assertion_object,
                    request_body=request_body,
                    payload=payload,
                    app_build=x_app_attest_app_build,
                )
                enforce_rate_limits(
                    (map_create_ip_policy, client_ip(request)),
                    (map_create_installation_policy, registered_installation_id),
                )
                return public_job(
                    service.create_job(payload),
                    registered_installation_id,
                    trust_capabilities,
                    app_build,
                    app_git_sha,
                    app_build_sha256,
                    reader_contract=x_map_stream_reader_contract,
                )
        except AdmissionCapacityError as exc:
            raise HTTPException(
                status_code=exc.status_code,
                detail=exc.response_detail(),
                headers={"Retry-After": str(exc.retry_after_seconds)},
            ) from exc
        except UnsupportedRendererTargetError as exc:
            raise HTTPException(status_code=400, detail=exc.response_detail()) from exc
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc

    @app.get("/v1/map-jobs")
    def list_map_jobs(
        clientInstallationId: str | None = None,
        x_installation_token: str | None = Header(
            default=None,
            alias="X-Installation-Token",
        ),
        x_map_stream_trust: str | None = Header(
            default=None,
            alias="X-Map-Stream-Trust",
        ),
        x_map_stream_app_build: str | None = Header(
            default=None,
            alias="X-Map-Stream-App-Build",
        ),
        x_map_stream_app_git_sha: str | None = Header(
            default=None,
            alias="X-Map-Stream-App-Git-Sha",
        ),
        x_map_stream_app_build_sha256: str | None = Header(
            default=None,
            alias="X-Map-Stream-App-Build-Sha256",
        ),
        x_map_stream_reader_contract: Literal["1"] | None = Header(
            default=None,
            alias="X-Map-Stream-Reader-Contract",
        ),
    ) -> dict[str, Any]:
        if clientInstallationId is None:
            raise HTTPException(status_code=400, detail="clientInstallationId is required")
        try:
            trust_capabilities = client_map_stream_trust_capabilities(x_map_stream_trust)
            app_build, app_git_sha, app_build_sha256 = client_map_stream_app_identity(
                x_map_stream_app_build,
                x_map_stream_app_git_sha,
                x_map_stream_app_build_sha256,
            )
            installation_id = verify_registered_installation(
                clientInstallationId,
                x_installation_token,
            )
            jobs = service.list_jobs(client_installation_id=installation_id)
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        return {
            "jobs": [
                public_job(
                    job,
                    installation_id,
                    trust_capabilities,
                    app_build,
                    app_git_sha,
                    app_build_sha256,
                    reader_contract=x_map_stream_reader_contract,
                )
                for job in jobs
            ]
        }

    @app.get("/v1/map-jobs/{job_id}")
    def get_map_job(
        job_id: str,
        clientInstallationId: str | None = None,
        x_installation_token: str | None = Header(
            default=None,
            alias="X-Installation-Token",
        ),
        x_map_stream_trust: str | None = Header(
            default=None,
            alias="X-Map-Stream-Trust",
        ),
        x_map_stream_app_build: str | None = Header(
            default=None,
            alias="X-Map-Stream-App-Build",
        ),
        x_map_stream_app_git_sha: str | None = Header(
            default=None,
            alias="X-Map-Stream-App-Git-Sha",
        ),
        x_map_stream_app_build_sha256: str | None = Header(
            default=None,
            alias="X-Map-Stream-App-Build-Sha256",
        ),
        x_map_stream_reader_contract: Literal["1"] | None = Header(
            default=None,
            alias="X-Map-Stream-Reader-Contract",
        ),
    ) -> dict[str, Any]:
        try:
            trust_capabilities = client_map_stream_trust_capabilities(x_map_stream_trust)
            app_build, app_git_sha, app_build_sha256 = client_map_stream_app_identity(
                x_map_stream_app_build,
                x_map_stream_app_git_sha,
                x_map_stream_app_build_sha256,
            )
            installation_id = verify_registered_installation(
                clientInstallationId,
                x_installation_token,
            )
            return public_job(
                service.get_job_for_installation(job_id, installation_id),
                installation_id,
                trust_capabilities,
                app_build,
                app_git_sha,
                app_build_sha256,
                reader_contract=x_map_stream_reader_contract,
            )
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        except KeyError as exc:
            raise HTTPException(status_code=404, detail="job not found") from exc

    @app.patch("/v1/map-jobs/{job_id}/display-name")
    def update_map_display_name(
        job_id: str,
        payload: dict[str, Any],
        clientInstallationId: str | None = None,
        x_installation_token: str | None = Header(
            default=None,
            alias="X-Installation-Token",
        ),
    ) -> dict[str, Any]:
        if clientInstallationId is None:
            raise HTTPException(status_code=400, detail="clientInstallationId is required")
        if set(payload) != {"displayName"}:
            raise HTTPException(status_code=400, detail="display-name request has invalid fields")
        try:
            verify_registered_installation(
                clientInstallationId,
                x_installation_token,
            )
            job = service.update_user_label_for_installation(
                job_id,
                clientInstallationId,
                payload.get("displayName"),
            )
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        except KeyError as exc:
            raise HTTPException(status_code=404, detail="job not found") from exc
        return {
            "jobId": job.job_id,
            "userLabel": job.user_label,
            "downloadCount": len(job.download_receipts),
        }

    @app.post("/v1/map-jobs/{job_id}/catalog-library")
    def attach_map_catalog_library(
        job_id: str,
        payload: dict[str, Any],
        clientInstallationId: str | None = None,
        x_installation_token: str | None = Header(
            default=None,
            alias="X-Installation-Token",
        ),
    ) -> dict[str, Any]:
        if clientInstallationId is None:
            raise HTTPException(
                status_code=400,
                detail="clientInstallationId is required",
            )
        if set(payload) != {"libraryCredential"} or not isinstance(
            payload.get("libraryCredential"),
            str,
        ):
            raise HTTPException(
                status_code=400,
                detail="catalog-library request has invalid fields",
            )
        library_credential = payload["libraryCredential"]
        if not 32 <= len(library_credential) <= 128:
            raise HTTPException(
                status_code=400,
                detail="library credential is invalid",
            )
        if catalog_client is None:
            raise HTTPException(status_code=503, detail="map catalog is disabled")
        try:
            verify_registered_installation(
                clientInstallationId,
                x_installation_token,
            )
            job = service.get_job_for_installation(
                job_id,
                clientInstallationId,
            )
            if job.status != JobStatus.READY:
                raise HTTPException(status_code=409, detail="map is not ready")
            if job.catalog_publication_state != "finalized":
                job = publish_ready_job(
                    service.store,
                    catalog_client,
                    job_id,
                    artifact_store=artifact_store,
                )
            if (
                job.catalog_publication_state != "finalized"
                or not job.catalog_publication_id
            ):
                raise HTTPException(
                    status_code=503,
                    detail="map catalog publication is pending",
                )
            result = catalog_client.attach_library(
                publication_id_value=job.catalog_publication_id,
                library_credential=library_credential,
                alias=job.user_label,
            )
        except CatalogPublicationError as exc:
            raise HTTPException(status_code=503, detail=str(exc)) from exc
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        except KeyError as exc:
            raise HTTPException(status_code=404, detail="job not found") from exc
        return {
            "jobId": job.job_id,
            "catalogPublicationId": job.catalog_publication_id,
            "catalogMapEntryId": result.get("mapEntryId"),
            "alias": result.get("alias"),
            "aliasRevision": result.get("aliasRevision"),
        }

    @app.post("/v1/map-jobs/{job_id}/downloads")
    def record_map_download(
        job_id: str,
        payload: dict[str, Any],
        clientInstallationId: str | None = None,
        x_installation_token: str | None = Header(
            default=None,
            alias="X-Installation-Token",
        ),
    ) -> dict[str, Any]:
        if clientInstallationId is None:
            raise HTTPException(status_code=400, detail="clientInstallationId is required")
        try:
            verify_registered_installation(
                clientInstallationId,
                x_installation_token,
            )
            job = service.record_download_for_installation(
                job_id,
                clientInstallationId,
                payload,
            )
        except MapJobNotReadyForReceiptError as exc:
            raise HTTPException(
                status_code=409,
                detail={
                    "code": "map_job_not_ready",
                    "message": str(exc),
                    "status": exc.status,
                },
            ) from exc
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        except KeyError as exc:
            raise HTTPException(status_code=404, detail="job not found") from exc
        return {
            "jobId": job.job_id,
            "userLabel": job.user_label,
            "downloadCount": len(job.download_receipts),
            "firstDownloadedAt": (
                job.download_receipts[0].downloaded_at
                if job.download_receipts
                else None
            ),
            "lastDownloadedAt": (
                job.download_receipts[-1].downloaded_at
                if job.download_receipts
                else None
            ),
        }

    @app.post("/v1/map-jobs/{job_id}/run", dependencies=[Depends(require_admin_token)])
    def run_map_job(job_id: str, clientInstallationId: str | None = None) -> dict[str, Any]:
        if not inline_worker_enabled or map_stream_generation_enabled():
            raise HTTPException(status_code=503, detail="inline map workers are disabled")
        try:
            service.get_job_for_installation(job_id, clientInstallationId)
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        except KeyError as exc:
            raise HTTPException(status_code=404, detail="job not found") from exc
        try:
            completed = run_job(
                service.store,
                pipeline,
                job_id,
                monitoring_store=monitoring_store,
                estimate_coordinator=estimate_coordinator,
            )
            if completed.status == JobStatus.READY:
                completed = publish_ready_job(
                    service.store,
                    catalog_client,
                    job_id,
                    artifact_store=artifact_store,
                )
            return completed.to_dict()
        except JobClaimError as exc:
            raise HTTPException(status_code=409, detail=str(exc)) from exc

    @app.post("/v1/map-jobs/{job_id}/cancel")
    def cancel_map_job(
        job_id: str,
        clientInstallationId: str | None = None,
        x_installation_token: str | None = Header(
            default=None,
            alias="X-Installation-Token",
        ),
        x_map_stream_trust: str | None = Header(
            default=None,
            alias="X-Map-Stream-Trust",
        ),
        x_map_stream_app_build: str | None = Header(
            default=None,
            alias="X-Map-Stream-App-Build",
        ),
        x_map_stream_app_git_sha: str | None = Header(
            default=None,
            alias="X-Map-Stream-App-Git-Sha",
        ),
        x_map_stream_app_build_sha256: str | None = Header(
            default=None,
            alias="X-Map-Stream-App-Build-Sha256",
        ),
        x_map_stream_reader_contract: Literal["1"] | None = Header(
            default=None,
            alias="X-Map-Stream-Reader-Contract",
        ),
    ) -> dict[str, Any]:
        try:
            trust_capabilities = client_map_stream_trust_capabilities(x_map_stream_trust)
            app_build, app_git_sha, app_build_sha256 = client_map_stream_app_identity(
                x_map_stream_app_build,
                x_map_stream_app_git_sha,
                x_map_stream_app_build_sha256,
            )
            installation_id = verify_registered_installation(
                clientInstallationId,
                x_installation_token,
            )
            service.get_job_for_installation(job_id, installation_id)
            return public_job(
                service.cancel_job(job_id),
                installation_id,
                trust_capabilities,
                app_build,
                app_git_sha,
                app_build_sha256,
                reader_contract=x_map_stream_reader_contract,
            )
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        except KeyError as exc:
            raise HTTPException(status_code=404, detail="job not found") from exc

    @app.post("/v1/workers/run-next", dependencies=[Depends(require_admin_token)])
    def run_next_job() -> dict[str, Any]:
        if not inline_worker_enabled or map_stream_generation_enabled():
            raise HTTPException(status_code=503, detail="inline map workers are disabled")
        result = MapWorker(
            service.store,
            pipeline,
            monitoring_store=monitoring_store,
            estimate_coordinator=estimate_coordinator,
            catalog_client=catalog_client,
        ).run_next()
        return {
            "workerId": result.worker_id,
            "processed": result.processed,
            "job": result.job.to_dict() if result.job else None,
            "monitoring": result.monitoring_event,
        }

    @app.post("/v1/source-regions/{region_id}/cache", dependencies=[Depends(require_admin_token)])
    def cache_source_region(region_id: str) -> dict[str, Any]:
        matches = [region for region in service.source_index.all_regions(include_dynamic=True) if region.id == region_id]
        if not matches:
            raise HTTPException(status_code=404, detail="source region not found")
        try:
            cached = source_cache.ensure(matches[0], force=True)
        except SourceCacheError as exc:
            raise HTTPException(status_code=502, detail=str(exc)) from exc
        return {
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
        }

    @app.post("/v1/maintenance/expire", dependencies=[Depends(require_admin_token)])
    def expire_map_packs(payload: dict[str, Any] | None = None) -> dict[str, int]:
        older_than_days = (payload or {}).get("olderThanDays", 30)
        if isinstance(older_than_days, bool) or not isinstance(older_than_days, int):
            raise HTTPException(status_code=400, detail="olderThanDays must be an integer")
        if not 1 <= older_than_days <= 3_650:
            raise HTTPException(status_code=400, detail="olderThanDays must be between 1 and 3650")
        return {
            "expired": expire_ready_jobs(
                service.store,
                older_than_days=older_than_days,
                artifact_store=None,
            )
        }

    @app.post("/v1/maintenance/cleanup-work", dependencies=[Depends(require_admin_token)])
    def cleanup_work() -> dict[str, int]:
        return {"removed": cleanup_work_dirs(data_root / "work", service.store)}

    @app.get("/v1/map-packs/{map_id}")
    def get_map_pack(
        map_id: str,
        clientInstallationId: str | None = None,
        x_installation_token: str | None = Header(
            default=None,
            alias="X-Installation-Token",
        ),
        x_map_stream_trust: str | None = Header(
            default=None,
            alias="X-Map-Stream-Trust",
        ),
        x_map_stream_app_build: str | None = Header(
            default=None,
            alias="X-Map-Stream-App-Build",
        ),
        x_map_stream_app_git_sha: str | None = Header(
            default=None,
            alias="X-Map-Stream-App-Git-Sha",
        ),
        x_map_stream_app_build_sha256: str | None = Header(
            default=None,
            alias="X-Map-Stream-App-Build-Sha256",
        ),
        x_map_stream_reader_contract: Literal["1"] | None = Header(
            default=None,
            alias="X-Map-Stream-Reader-Contract",
        ),
    ) -> dict[str, Any]:
        try:
            trust_capabilities = client_map_stream_trust_capabilities(x_map_stream_trust)
            app_build, app_git_sha, app_build_sha256 = client_map_stream_app_identity(
                x_map_stream_app_build,
                x_map_stream_app_git_sha,
                x_map_stream_app_build_sha256,
            )
            installation_id = verify_registered_installation(
                clientInstallationId,
                x_installation_token,
            )
            job = service.find_by_map_id(
                map_id,
                client_installation_id=installation_id,
            )
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        if not job or job.status != JobStatus.READY:
            raise HTTPException(status_code=404, detail="map pack not found")
        return public_job(
            job,
            installation_id,
            trust_capabilities,
            app_build,
            app_git_sha,
            app_build_sha256,
            reader_contract=x_map_stream_reader_contract,
        )

    @app.post("/v1/map-packs/{map_id}/download-url")
    def create_download_url(
        request: Request,
        map_id: str,
        clientInstallationId: str | None = None,
        jobId: str | None = None,
        x_installation_token: str | None = Header(
            default=None,
            alias="X-Installation-Token",
        ),
    ) -> dict[str, Any]:
        try:
            registered_installation_id = verify_registered_installation(
                clientInstallationId,
                x_installation_token,
            )
            enforce_rate_limits(
                (download_url_ip_policy, client_ip(request)),
                (
                    download_url_installation_policy,
                    registered_installation_id,
                ),
            )
            if jobId is not None:
                job = service.get_job_for_installation(
                    jobId,
                    registered_installation_id,
                )
                if job.map_id != map_id:
                    job = None
            else:
                # Preserve older clients that only identify a stable map ID.
                job = service.find_by_map_id(
                    map_id,
                    client_installation_id=registered_installation_id,
                )
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        except KeyError as exc:
            raise HTTPException(status_code=404, detail="map pack not ready") from exc
        if not job or job.status != JobStatus.READY or not job.pack_path:
            raise HTTPException(status_code=404, detail="map pack not ready")
        signed = download_signer.sign(map_id, job.pack_path, ttl_seconds=900)
        return {
            "mapId": map_id,
            "url": f"/v1/map-packs/{map_id}/download?jobId={job.job_id}&{signed.query()}",
            "expiresAt": signed.expires_at,
            "expiresInSeconds": 900,
        }

    @app.post("/v1/map-packs/{map_id}/artifacts/{artifact_format}/download-url")
    def create_artifact_download_url(
        request: Request,
        map_id: str,
        artifact_format: str,
        clientInstallationId: str | None = None,
        jobId: str | None = None,
        signedManifestReceipt: str | None = None,
        x_installation_token: str | None = Header(
            default=None,
            alias="X-Installation-Token",
        ),
        x_map_stream_trust: str | None = Header(
            default=None,
            alias="X-Map-Stream-Trust",
        ),
        x_map_stream_app_build: str | None = Header(
            default=None,
            alias="X-Map-Stream-App-Build",
        ),
        x_map_stream_app_git_sha: str | None = Header(
            default=None,
            alias="X-Map-Stream-App-Git-Sha",
        ),
        x_map_stream_app_build_sha256: str | None = Header(
            default=None,
            alias="X-Map-Stream-App-Build-Sha256",
        ),
        x_map_stream_reader_contract: Literal["1"] | None = Header(
            default=None,
            alias="X-Map-Stream-Reader-Contract",
        ),
    ) -> dict[str, Any]:
        try:
            trust_capabilities = client_map_stream_trust_capabilities(x_map_stream_trust)
            app_build, app_git_sha, app_build_sha256 = client_map_stream_app_identity(
                x_map_stream_app_build,
                x_map_stream_app_git_sha,
                x_map_stream_app_build_sha256,
            )
            registered_installation_id = verify_registered_installation(
                clientInstallationId,
                x_installation_token,
            )
            enforce_rate_limits(
                (download_url_ip_policy, client_ip(request)),
                (
                    download_url_installation_policy,
                    registered_installation_id,
                ),
            )
            if jobId is not None:
                job = service.get_job_for_installation(
                    jobId,
                    registered_installation_id,
                )
                if job.map_id != map_id:
                    job = None
            else:
                job = service.find_by_map_id(
                    map_id,
                    client_installation_id=registered_installation_id,
                )
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        except KeyError as exc:
            raise HTTPException(status_code=404, detail="map artifact not ready") from exc
        if not job or job.status != JobStatus.READY:
            raise HTTPException(status_code=404, detail="map artifact not ready")
        if (
            artifact_format == BIKE_MAP_STREAM_FORMAT
            and not map_stream_rollout.includes(clientInstallationId)
        ):
            raise HTTPException(status_code=404, detail="map artifact not ready")
        if artifact_format == BIKE_MAP_STREAM_FORMAT and signedManifestReceipt is None:
            raise HTTPException(
                status_code=400,
                detail="signedManifestReceipt is required for map stream URL refresh",
            )
        artifact = next(
            (
                value
                for value in job.artifacts
                if value.format == artifact_format
                and (
                    signedManifestReceipt is None
                    or value.signed_manifest_receipt == signedManifestReceipt
                )
            ),
            None,
        )
        if artifact is None:
            raise HTTPException(status_code=404, detail="map artifact not ready")
        if (
            artifact_format == BIKE_MAP_STREAM_FORMAT
            and not map_stream_rollout.allows_artifact(
                clientInstallationId,
                artifact.signature_key_id,
                artifact.signature_key_sha256,
                artifact.producer_build_sha256,
                artifact.producer_image_digest,
                trust_capabilities,
                app_build,
                app_git_sha,
                app_build_sha256,
                compatibility_contract=job.compatibility_contract,
            )
        ):
            raise HTTPException(status_code=404, detail="map artifact not ready")
        expires_in_seconds = 900
        external_url = artifact_store.create_download_url(
            artifact.object_key,
            expires_in_seconds=expires_in_seconds,
            filename=artifact.filename,
            media_type=artifact.media_type,
        )
        if external_url is None:
            signed = download_signer.sign(
                map_id,
                artifact.object_key,
                ttl_seconds=expires_in_seconds,
            )
            external_url = (
                f"/v1/map-packs/{map_id}/artifacts/{artifact.format}/download"
                f"?jobId={job.job_id}&{signed.query()}"
            )
            expires_at = signed.expires_at
        else:
            expires_at = int(time.time()) + expires_in_seconds
        return {
            **artifact.to_dict(),
            **(
                map_stream_rollout.artifact_delivery_requirements(
                    app_build, app_git_sha, app_build_sha256,
                    reader_contract=x_map_stream_reader_contract,
                    compatibility_contract=job.compatibility_contract,
                )
                if artifact_format == BIKE_MAP_STREAM_FORMAT
                else {}
            ),
            "url": external_url,
            "expiresAt": expires_at,
            "expiresInSeconds": expires_in_seconds,
        }

    @app.get("/v1/map-packs/{map_id}/artifacts/{artifact_format}/download")
    def download_map_artifact(
        map_id: str,
        artifact_format: str,
        jobId: str,
        expires: int,
        signature: str,
    ):
        try:
            job = service.get_job(jobId)
        except (KeyError, ValueError) as exc:
            raise HTTPException(status_code=404, detail="map artifact not ready") from exc
        if job.map_id != map_id or job.status != JobStatus.READY:
            raise HTTPException(status_code=404, detail="map artifact not ready")
        artifact = next(
            (value for value in job.artifacts if value.format == artifact_format),
            None,
        )
        if artifact is None:
            raise HTTPException(status_code=404, detail="map artifact not ready")
        try:
            download_signer.verify(
                map_id,
                artifact.object_key,
                expires_at=expires,
                signature=signature,
            )
        except DownloadTokenError as exc:
            raise HTTPException(status_code=403, detail=str(exc)) from exc
        artifact_path = artifact_store.local_path(artifact.object_key)
        if artifact_path is None:
            raise HTTPException(status_code=404, detail="map artifact file not found")
        return FileResponse(
            artifact_path,
            media_type=artifact.media_type,
            filename=artifact.filename,
        )

    @app.get("/v1/map-packs/{map_id}/download")
    def download_map_pack(
        map_id: str,
        expires: int,
        signature: str,
        jobId: str | None = None,
    ):
        if jobId is not None:
            try:
                job = service.get_job(jobId)
            except (KeyError, ValueError) as exc:
                raise HTTPException(status_code=404, detail="map pack not ready") from exc
            if job.map_id != map_id:
                raise HTTPException(status_code=404, detail="map pack not ready")
        else:
            # Preserve already-issued pre-deploy URLs for their short TTL.
            job = service.find_by_map_id(map_id, allow_owned_without_installation=True)
        if not job or job.status != JobStatus.READY or not job.pack_path:
            raise HTTPException(status_code=404, detail="map pack not ready")
        pack_path = Path(job.pack_path)
        try:
            download_signer.verify(map_id, pack_path, expires_at=expires, signature=signature)
        except DownloadTokenError as exc:
            if jobId is not None:
                raise HTTPException(status_code=403, detail=str(exc)) from exc

            # URLs issued before job-specific artifacts were deployed did not
            # include a job ID and were signed against packs/<mapId>.zip.
            legacy_pack_path = pipeline.paths.pack_root / f"{map_id}.zip"
            try:
                download_signer.verify(
                    map_id,
                    legacy_pack_path,
                    expires_at=expires,
                    signature=signature,
                )
            except DownloadTokenError as legacy_exc:
                raise HTTPException(status_code=403, detail=str(legacy_exc)) from legacy_exc
            pack_path = legacy_pack_path
        if not pack_path.exists():
            raise HTTPException(status_code=404, detail="map pack file not found")
        return FileResponse(pack_path, media_type="application/zip", filename=pack_path.name)

    if os.environ.get("BICINO_SOCIAL_ENABLED", "false").lower() == "true":
        from .social.api import create_app as create_social_app
        app.mount("/v1/social", create_social_app())

    return app
