from __future__ import annotations

import fcntl
import hashlib
import json
import logging
import math
import os
import re
import shutil
import stat
import tempfile
import time
import urllib.error
import urllib.request
from .source_http import GWDG_EXTRACT_ROOT, open_geofabrik_url
from contextlib import ExitStack, contextmanager
from dataclasses import dataclass, replace
from datetime import datetime, timezone
from pathlib import Path

from .building_storage_admission import DEFAULT_BUILDING_STORAGE_RESERVE_BYTES
from .models import SourceRegion, utc_now_iso
from .source_merge import UnsafeMerge, merge_extracts
from .osmfr_fallback import (
    OSMFR_BASE, fallback_url, is_upstream_unavailable, validate_pbf_header,
)

logger = logging.getLogger(__name__)


def source_file_revision(path: Path) -> str | None:
    try:
        metadata = path.lstat()
    except OSError:
        return None
    if not stat.S_ISREG(metadata.st_mode):
        return None
    return f"{metadata.st_ino:x}-{metadata.st_mtime_ns:x}-{metadata.st_size:x}"


class SourceCacheError(RuntimeError):
    """Raised when an OSM source PBF cannot be cached or verified."""


class SourceCacheCancelled(SourceCacheError):
    """Raised when an in-flight source cache operation is cancelled."""


class SourceCacheStorageError(SourceCacheError):
    """Raised before a source download would violate the disk reserve."""


DEFAULT_SOURCE_REVALIDATE_SECONDS = 24 * 60 * 60
MAX_SOURCE_DOWNLOAD_REQUESTS = 512


@dataclass(frozen=True)
class SourceSizeHint:
    bytes: int
    fresh: bool


@dataclass(frozen=True)
class CachedSource:
    region_id: str
    path: Path
    bytes: int
    sha256: str
    cached_at: str
    source_url: str | None = None
    resolved_url: str | None = None
    etag: str | None = None
    last_modified: str | None = None
    downloaded_at: str | None = None
    validated_at: str | None = None
    source_published_at: str | None = None
    input_snapshots: dict[str, str] | None = None


def default_backend_data_root(repo_root: str | Path) -> Path:
    root = Path(repo_root)
    relocated = root / "map-platform" / "backend" / "data"
    legacy = root / "backend" / "data"
    metadata_entries = {".gitkeep", ".DS_Store"}

    def has_runtime_state(path: Path) -> bool:
        try:
            return any(child.name not in metadata_entries for child in path.iterdir())
        except FileNotFoundError:
            return False

    legacy_has_state = has_runtime_state(legacy)
    relocated_has_state = has_runtime_state(relocated)
    if legacy_has_state and relocated_has_state:
        raise RuntimeError(
            "both backend/data and map-platform/backend/data contain local "
            "runtime state; set MAP_PLATFORM_DATA_ROOT explicitly"
        )
    if legacy_has_state:
        return legacy
    return relocated


class SourceCache:
    def __init__(
        self,
        repo_root: str | Path,
        metadata_path: str | Path | None = None,
        data_root: str | Path | None = None,
        *,
        lock_stale_seconds: float = 3600.0,
        revalidate_after_seconds: float | None = None,
    ):
        self.repo_root = Path(repo_root)
        self.data_root = (
            Path(data_root)
            if data_root
            else default_backend_data_root(self.repo_root)
        )
        self.metadata_path = (
            Path(metadata_path)
            if metadata_path
            else self.data_root / "source-cache.json"
        )
        self.lock_stale_seconds = lock_stale_seconds
        self.osmfr_fallback_enabled = os.environ.get(
            "MAP_PLATFORM_OSMFR_FALLBACK", "1"
        ).lower() not in {"0", "false", "no", "off"}
        raw_revalidation_seconds = revalidate_after_seconds
        if raw_revalidation_seconds is None:
            raw_revalidation_seconds = os.environ.get(
                "MAP_PLATFORM_SOURCE_CACHE_REVALIDATE_SECONDS",
                str(DEFAULT_SOURCE_REVALIDATE_SECONDS),
            )
        if isinstance(raw_revalidation_seconds, bool):
            raise ValueError("source cache revalidation interval must be numeric")
        try:
            interval = float(raw_revalidation_seconds)
        except (TypeError, ValueError) as exc:
            raise ValueError("source cache revalidation interval must be numeric") from exc
        if not math.isfinite(interval) or interval < 0:
            raise ValueError(
                "source cache revalidation interval must be finite and nonnegative"
            )
        self.revalidate_after_seconds = interval
        self.metadata_path.parent.mkdir(parents=True, exist_ok=True)

    def ensure(
        self,
        region: SourceRegion,
        *,
        force: bool = False,
        cancellation_check=None,
        minimum_free_bytes: int | None = None,
    ) -> CachedSource:
        """Try the primary, then one known alternative on upstream failure.

        Each attempt uses the same locking, reserve, hashing and atomic-replace
        path. The failed attempt has closed its response and removed its .tmp
        before failover; validators and partial bytes never cross providers.
        """
        if region.parts or region.id.startswith("combined-"):
            raise SourceCacheError("combined extracts require local preparation")
        if minimum_free_bytes is None:
            raw = os.environ.get("MAP_PLATFORM_BUILDING_STORAGE_RESERVE_BYTES", "").strip()
            try:
                minimum_free_bytes = int(raw) if raw else DEFAULT_BUILDING_STORAGE_RESERVE_BYTES
            except ValueError as exc:
                raise SourceCacheStorageError("invalid source storage reserve") from exc
        options = {
            "force": force,
            "cancellation_check": cancellation_check,
            "minimum_free_bytes": minimum_free_bytes,
        }
        try:
            return self._ensure(region, **options)
        except (SourceCacheCancelled, SourceCacheStorageError):
            raise
        except SourceCacheError as primary_error:
            alternative_url = (
                fallback_url(region) if self.osmfr_fallback_enabled else None
            )
            if (
                alternative_url is None
                or not is_upstream_unavailable(primary_error.__cause__)
            ):
                raise
            _raise_if_cancelled(cancellation_check)
            logger.warning(
                "Source %s unavailable from Geofabrik; trying OpenStreetMap France: %s",
                region.id,
                alternative_url,
            )
            alternative = replace(region, url=alternative_url, published_at=None)
            try:
                return self._ensure(alternative, **options)
            except (SourceCacheCancelled, SourceCacheStorageError):
                raise
            except SourceCacheError as fallback_error:
                raise SourceCacheError(
                    f"both source providers failed for {region.id}; "
                    f"Geofabrik: {primary_error}; OpenStreetMap France: {fallback_error}"
                ) from fallback_error

    def _ensure(
        self,
        region: SourceRegion,
        *,
        force: bool = False,
        cancellation_check=None,
        minimum_free_bytes: int,
    ) -> CachedSource:
        if (
            isinstance(minimum_free_bytes, bool)
            or not isinstance(minimum_free_bytes, int)
            or minimum_free_bytes <= 0
        ):
            raise SourceCacheStorageError(
                "source cache minimum free bytes must be positive"
            )
        target = self._target_path(region)
        target.parent.mkdir(parents=True, exist_ok=True)
        lock_path = target.with_suffix(target.suffix + ".lock")
        if target.exists() and not force:
            with self._lock(
                lock_path,
                cancellation_check=cancellation_check,
                exclusive=False,
            ):
                try:
                    cached = self._cached_source(
                        region,
                        target,
                        cancellation_check=cancellation_check,
                    )
                    self._verify_expected_checksum(region, cached.sha256)
                except SourceCacheCancelled:
                    raise
                except SourceCacheError:
                    pass
                else:
                    if not self._requires_revalidation(region, cached):
                        self._record(
                            cached,
                            cancellation_check=cancellation_check,
                        )
                        return cached
        with self._lock(
            lock_path,
            cancellation_check=cancellation_check,
            exclusive=True,
        ):
            existing = None
            if target.exists() and not force:
                try:
                    existing = self._cached_source(
                        region,
                        target,
                        cancellation_check=cancellation_check,
                    )
                    self._verify_expected_checksum(region, existing.sha256)
                except SourceCacheCancelled:
                    raise
                except SourceCacheError:
                    # Preserve the stable path until a replacement has been
                    # verified, but never reuse validators from bytes that
                    # failed their configured checksum.
                    existing = None
                else:
                    if not self._requires_revalidation(region, existing):
                        self._record(
                            existing,
                            cancellation_check=cancellation_check,
                        )
                        return existing

            if not region.url:
                raise SourceCacheError(f"source region {region.id} has no download URL")

            tmp_path = target.with_suffix(target.suffix + ".tmp")
            if tmp_path.exists():
                tmp_path.unlink()

            # Per-source locks do not serialize different regions. Hold one
            # data-volume lock from admission through atomic publication so
            # concurrent cold downloads cannot each spend the same free bytes.
            storage_lock_path = self.data_root / ".source-cache-storage.lock"
            published = False
            try:
                with self._lock(
                    storage_lock_path,
                    cancellation_check=cancellation_check,
                    exclusive=True,
                ):
                    self._require_download_capacity(
                        target.parent,
                        minimum_free_bytes=minimum_free_bytes,
                    )

                    try:
                        conditional_headers = (
                            self._conditional_headers(region, existing)
                            if existing is not None and not force
                            else {}
                        )
                        download_url = region.url
                        request_headers = conditional_headers
                        downloaded_bytes = 0
                        expected_bytes = None
                        resolved_url = region.url
                        response_etag = None
                        response_last_modified = None
                        for request_number in range(
                            1,
                            MAX_SOURCE_DOWNLOAD_REQUESTS + 1,
                        ):
                            request = (
                                urllib.request.Request(
                                    download_url,
                                    headers=request_headers,
                                )
                                if request_headers
                                else download_url
                            )
                            opener = open_geofabrik_url if region.provider == "geofabrik" else urllib.request.urlopen
                            with opener(
                                request, timeout=60
                            ) as response:
                                headers = getattr(response, "headers", None)
                                content_length = _content_length(headers)
                                content_range = _content_range(headers)
                                if downloaded_bytes:
                                    status = _response_status(response)
                                    if status != 206 or content_range is None:
                                        raise SourceCacheError(
                                            "source server did not honor a safe resume request"
                                        )
                                    range_start, range_end, range_total = content_range
                                    if range_start != downloaded_bytes:
                                        raise SourceCacheError(
                                            "source resume range does not match partial download"
                                        )
                                    if expected_bytes != range_total:
                                        raise SourceCacheError(
                                            "source size changed during resumed download"
                                        )
                                    if (
                                        content_length is not None
                                        and content_length != range_end - range_start + 1
                                    ):
                                        raise SourceCacheError(
                                            "source resume Content-Length does not match Content-Range"
                                        )
                                    output_mode = "ab"
                                else:
                                    if content_range is not None:
                                        raise SourceCacheError(
                                            "source returned an unexpected partial response"
                                        )
                                    expected_bytes = content_length
                                    output_mode = "wb"

                                if content_length is not None:
                                    self._require_download_capacity(
                                        target.parent,
                                        minimum_free_bytes=minimum_free_bytes,
                                        incoming_bytes=content_length,
                                    )

                                observed_etag = (
                                    headers.get("ETag")
                                    if headers is not None
                                    else None
                                )
                                observed_last_modified = (
                                    headers.get("Last-Modified")
                                    if headers is not None
                                    else None
                                )
                                if (
                                    response_etag is not None
                                    and observed_etag is not None
                                    and observed_etag != response_etag
                                ):
                                    raise SourceCacheError(
                                        "source ETag changed during resumed download"
                                    )
                                if (
                                    response_last_modified is not None
                                    and observed_last_modified is not None
                                    and observed_last_modified != response_last_modified
                                ):
                                    raise SourceCacheError(
                                        "source Last-Modified changed during resumed download"
                                    )
                                response_etag = response_etag or observed_etag
                                response_last_modified = (
                                    response_last_modified or observed_last_modified
                                )
                                observed_url = (
                                    response.geturl()
                                    if hasattr(response, "geturl")
                                    else download_url
                                )
                                if downloaded_bytes and observed_url != resolved_url:
                                    raise SourceCacheError(
                                        "source URL changed during resumed download"
                                    )
                                resolved_url = observed_url

                                with tmp_path.open(output_mode) as output:
                                    while True:
                                        _raise_if_cancelled(cancellation_check)
                                        chunk = response.read(1024 * 1024)
                                        if not chunk:
                                            break
                                        self._require_download_capacity(
                                            target.parent,
                                            minimum_free_bytes=minimum_free_bytes,
                                            incoming_bytes=len(chunk),
                                        )
                                        output.write(chunk)
                                _raise_if_cancelled(cancellation_check)

                            received_bytes = tmp_path.stat().st_size
                            if expected_bytes is None or received_bytes == expected_bytes:
                                break
                            if received_bytes > expected_bytes:
                                raise SourceCacheError(
                                    "source response exceeded its declared Content-Length"
                                )
                            if received_bytes <= downloaded_bytes:
                                raise SourceCacheError(
                                    "source response ended before Content-Length without progress"
                                )
                            validator = _if_range_validator(
                                response_etag,
                                response_last_modified,
                            )
                            if validator is None:
                                raise SourceCacheError(
                                    "source response ended before Content-Length and cannot be resumed safely"
                                )
                            downloaded_bytes = received_bytes
                            # A mirror is only trusted via a fresh provider redirect.
                            # The URL and validators above must still match on resume.
                            download_url = (
                                region.url if resolved_url.startswith(GWDG_EXTRACT_ROOT) else resolved_url
                            )
                            request_headers = {
                                "Range": f"bytes={downloaded_bytes}-",
                                "If-Range": validator,
                            }
                        else:
                            raise SourceCacheError(
                                "source response remained incomplete after "
                                f"{MAX_SOURCE_DOWNLOAD_REQUESTS} requests"
                            )
                    except urllib.error.HTTPError as exc:
                        if (
                            exc.code == 304
                            and existing is not None
                            and not force
                            and conditional_headers
                        ):
                            resolved_url = exc.geturl()
                            if resolved_url == region.url and existing.resolved_url:
                                resolved_url = existing.resolved_url
                            validated = self._validated_cached_source(
                                region,
                                existing,
                                resolved_url=resolved_url,
                                etag=exc.headers.get("ETag") if exc.headers else None,
                                last_modified=(
                                    exc.headers.get("Last-Modified")
                                    if exc.headers
                                    else None
                                ),
                            )
                            exc.close()
                            self._record(
                                validated,
                                cancellation_check=cancellation_check,
                            )
                            return validated
                        exc.close()
                        raise SourceCacheError(
                            f"failed to download source PBF for {region.id}: {exc}"
                        ) from exc
                    except Exception as exc:
                        if isinstance(exc, SourceCacheError):
                            raise
                        raise SourceCacheError(
                            f"failed to download source PBF for {region.id}: {exc}"
                        ) from exc

                    if region.url.startswith(OSMFR_BASE):
                        if not resolved_url.startswith(OSMFR_BASE):
                            raise SourceCacheError("fallback redirected outside the trusted HTTPS source")
                        try:
                            validate_pbf_header(tmp_path)
                        except ValueError as exc:
                            raise SourceCacheError(str(exc)) from exc
                    downloaded_at = utc_now_iso()
                    cached = self._cached_source(
                        region,
                        tmp_path,
                        cancellation_check=cancellation_check,
                        provenance={
                            "sourceUrl": region.url,
                            "resolvedUrl": resolved_url,
                            "etag": response_etag,
                            "lastModified": response_last_modified,
                            "downloadedAt": downloaded_at,
                            "validatedAt": downloaded_at,
                            "sourcePublishedAt": region.published_at,
                        },
                    )
                    self._verify_expected_checksum(region, cached.sha256)
                    tmp_path.replace(target)
                    cached = replace(cached, path=target)
                    published = True
            finally:
                # Hashing, checksum validation, cancellation, and an atomic
                # replace failure are all still an unsuccessful publication.
                # Never leave a complete temporary PBF behind, and never touch
                # a stable target until the replace itself succeeds.
                if not published:
                    tmp_path.unlink(missing_ok=True)
            self._record(cached, cancellation_check=cancellation_check)
            return cached

    @staticmethod
    def _require_download_capacity(
        directory: Path,
        *,
        minimum_free_bytes: int,
        incoming_bytes: int = 0,
    ) -> None:
        try:
            free_bytes = shutil.disk_usage(directory).free
        except OSError as exc:
            raise SourceCacheStorageError(
                "source cache free space could not be measured"
            ) from exc
        required = minimum_free_bytes + incoming_bytes
        if free_bytes < required:
            raise SourceCacheStorageError(
                "source cache storage admission failed: "
                f"{free_bytes} free bytes is below {required} required bytes"
            )

    def ensure_combined(
        self, region: SourceRegion, *, run, cancellation_check, minimum_free_bytes: int,
    ) -> CachedSource:
        """Publish only a validated merge, keeping all inputs leased until publication."""
        if not region.parts or minimum_free_bytes <= 0:
            raise SourceCacheError("invalid combined source or storage reserve")
        target = self._target_path(region)
        target.parent.mkdir(parents=True, exist_ok=True)
        lock = target.with_suffix(target.suffix + ".lock")
        with self._lock(lock, cancellation_check=cancellation_check):
            _raise_if_cancelled(cancellation_check)
            if target.is_file():
                try:
                    current = self._cached_source(region, target, cancellation_check=cancellation_check)
                except SourceCacheCancelled:
                    raise
                except SourceCacheError:
                    pass
                else:
                    rows = self.metadata().get("sources", {})
                    inputs = rows.get(region.id, {}).get("inputSnapshots")
                    hints = self.selection_hints(list(region.parts))
                    if (inputs and not self._requires_revalidation(region, current)
                            and inputs == {p.id: rows.get(p.id, {}).get("sha256") for p in region.parts}
                            and len(hints) == len(region.parts) and all(h.fresh for h in hints.values())):
                        return current

            def check_capacity():
                _raise_if_cancelled(cancellation_check)
                self._require_download_capacity(target.parent, minimum_free_bytes=minimum_free_bytes)

            # Never wait for an exclusive refresh holding another input's lease.
            for part in region.parts:
                try:
                    self.ensure(part, cancellation_check=cancellation_check,
                                minimum_free_bytes=minimum_free_bytes)
                except (SourceCacheCancelled, SourceCacheStorageError):
                    raise
                except SourceCacheError as exc:
                    raise UnsafeMerge(f"source unavailable: {part.id}") from exc

            with ExitStack() as stack:
                sources = [
                    stack.enter_context(self.verified_lease(part, cancellation_check=cancellation_check))
                    for part in region.parts
                ]
                if any(src.source_url != part.url for src, part in zip(sources, region.parts)):
                    raise UnsafeMerge("combined source provider changed")
                with tempfile.TemporaryDirectory(dir=target.parent, prefix=".merge-") as directory:
                    result = Path(directory) / "combined.osm.pbf"
                    stamp = merge_extracts([src.path for src in sources], region.bounds, result,
                                           run=run, check_capacity=check_capacity)
                    check_capacity()
                    digest = _hash_file(result, cancellation_check=cancellation_check)
                    now = utc_now_iso()
                    cached = CachedSource(
                        region.id, target, result.stat().st_size, digest, now,
                        source_url=region.url, downloaded_at=now, validated_at=now,
                        source_published_at=stamp, input_snapshots={s.region_id: s.sha256 for s in sources},
                    )
                    _raise_if_cancelled(cancellation_check)
                    result.replace(target)
                    self._record(cached, cancellation_check=cancellation_check)
                    return cached

    def refresh(self, regions: list[SourceRegion], *, force: bool = False) -> list[CachedSource]:
        return [self.ensure(region, force=force) for region in regions]

    @contextmanager
    def verified_lease(self, region: SourceRegion, *, cancellation_check=None):
        """Hold the source replacement lock while a resolved snapshot is used."""
        target = self._target_path(region)
        lock_path = target.with_suffix(target.suffix + ".lock")
        with self._lock(
            lock_path,
            cancellation_check=cancellation_check,
            exclusive=False,
        ):
            cached = self._cached_source(
                region,
                target,
                cancellation_check=cancellation_check,
            )
            self._verify_expected_checksum(region, cached.sha256)
            yield cached

    def delete_cached_file(self, path: Path, *, revision: str) -> bool:
        # Leave historical snapshot metadata intact. The current cache index
        # excludes missing files, and the next download records the new bytes.
        lock = path.with_suffix(path.suffix + ".lock")
        with self._lock(lock, timeout_seconds=0):
            if source_file_revision(path) != revision:
                return False
            path.unlink()
            return True

    def metadata(self) -> dict[str, object]:
        if not self.metadata_path.exists():
            return {"schemaVersion": 1, "sources": {}, "snapshots": {}}
        return json.loads(self.metadata_path.read_text())

    def selection_hints(self, regions: list[SourceRegion]) -> dict[str, SourceSizeHint]:
        """Read advisory sizes once. Only the worker verifies and leases the actual bytes."""
        try:
            metadata = self.metadata()
        except (OSError, ValueError):
            return {}
        sources = metadata.get("sources") if isinstance(metadata, dict) else None
        if not isinstance(sources, dict):
            return {}
        hints = {}
        for region in regions:
            row = sources.get(region.id)
            if not isinstance(row, dict) or row.get("sourceUrl") != region.url:
                continue
            size = row.get("bytes")
            if type(size) is not int or size <= 0 or not region.local_path:
                continue
            if region.checksum and row.get("sha256") != region.checksum:
                continue
            path = self._target_path(region)
            if row.get("path") != str(path):
                continue
            try:
                info = path.lstat()
                resident = stat.S_ISREG(info.st_mode) and info.st_size == size
            except OSError:
                resident = False
            snapshot = CachedSource(
                region.id, path, size, row.get("sha256", ""), row.get("cachedAt", ""),
                source_url=region.url, validated_at=_optional_text(row.get("validatedAt")),
                source_published_at=_optional_text(row.get("sourcePublishedAt")),
            )
            try:
                fresh = resident and not self._requires_revalidation(region, snapshot)
            except (OSError, OverflowError, ValueError):
                # The worker may evict a file between the stat and freshness check.
                fresh = False
            hints[region.id] = SourceSizeHint(size, fresh)
        return hints

    def _metadata_for_region(self, region_id: str) -> dict[str, object]:
        sources = self.metadata().get("sources", {})
        if not isinstance(sources, dict):
            return {}
        value = sources.get(region_id, {})
        return dict(value) if isinstance(value, dict) else {}

    def _target_path(self, region: SourceRegion) -> Path:
        if not region.local_path:
            raise SourceCacheError(f"source region {region.id} has no localPath")
        path = Path(region.local_path)
        if not path.is_absolute():
            parts = path.parts
            data_prefixes = (
                ("map-platform", "backend", "data"),
                ("backend", "data"),
            )
            matching_prefix = next(
                (
                    prefix
                    for prefix in data_prefixes
                    if parts[: len(prefix)] == prefix
                ),
                None,
            )
            if matching_prefix is not None:
                path = self.data_root.joinpath(*parts[len(matching_prefix) :])
            else:
                path = self.repo_root / path
        return path

    def _cached_source(
        self,
        region: SourceRegion,
        path: Path,
        *,
        cancellation_check=None,
        provenance: dict[str, object] | None = None,
    ) -> CachedSource:
        if not path.exists():
            raise SourceCacheError(f"cached source is missing: {path}")
        sha256 = _hash_file(path, cancellation_check=cancellation_check)
        stored = self._metadata_for_region(region.id)
        if not path.stat().st_size:
            raise SourceCacheError(f"empty source for {region.id}")
        if stored.get("sha256") != sha256:
            # A fresh response or explicit matching pin can supersede a
            # snapshot. A recent mtime alone cannot explain a digest change.
            if (stored.get("sha256") and provenance is None
                    and (region.checksum or "").lower() != sha256):
                raise SourceCacheError(f"cached source digest changed for {region.id}")
            stored = {}
        provenance = {**stored, **(provenance or {})}
        downloaded_at = _optional_text(provenance.get("downloadedAt"))
        if downloaded_at is None:
            downloaded_at = _file_timestamp(path)
        return CachedSource(
            region_id=region.id,
            path=path,
            bytes=path.stat().st_size,
            sha256=sha256,
            cached_at=downloaded_at,
            source_url=_optional_text(provenance.get("sourceUrl")),
            resolved_url=_optional_text(provenance.get("resolvedUrl")),
            etag=_optional_text(provenance.get("etag")),
            last_modified=_optional_text(provenance.get("lastModified")),
            downloaded_at=downloaded_at,
            validated_at=_optional_text(provenance.get("validatedAt")),
            source_published_at=_optional_text(
                provenance.get("sourcePublishedAt")
            ),
        )

    def _requires_revalidation(
        self,
        region: SourceRegion,
        cached: CachedSource,
    ) -> bool:
        if region.checksum:
            return False
        accepted_urls = {region.url}
        if self.osmfr_fallback_enabled and (alternative := fallback_url(region)):
            accepted_urls.add(alternative)
        if cached.source_url is not None and cached.source_url not in accepted_urls:
            return True
        if (
            region.published_at is not None
            and cached.source_published_at != region.published_at
        ):
            return True
        checked_at = cached.validated_at or _file_timestamp(cached.path)
        checked_timestamp = _parse_timestamp(checked_at)
        if checked_timestamp is None:
            return True
        age_seconds = time.time() - checked_timestamp
        return age_seconds < 0 or age_seconds >= self.revalidate_after_seconds

    @staticmethod
    def _conditional_headers(
        region: SourceRegion,
        cached: CachedSource,
    ) -> dict[str, str]:
        if cached.source_url != region.url:
            return {}
        headers = {}
        if cached.etag:
            headers["If-None-Match"] = cached.etag
        if cached.last_modified:
            headers["If-Modified-Since"] = cached.last_modified
        return headers

    @staticmethod
    def _validated_cached_source(
        region: SourceRegion,
        cached: CachedSource,
        *,
        resolved_url: str | None,
        etag: str | None,
        last_modified: str | None,
    ) -> CachedSource:
        return CachedSource(
            region_id=cached.region_id,
            path=cached.path,
            bytes=cached.bytes,
            sha256=cached.sha256,
            cached_at=cached.cached_at,
            source_url=region.url,
            resolved_url=resolved_url or cached.resolved_url,
            etag=etag or cached.etag,
            last_modified=last_modified or cached.last_modified,
            downloaded_at=cached.downloaded_at,
            validated_at=utc_now_iso(),
            source_published_at=region.published_at,
        )

    def _record(self, cached: CachedSource, *, cancellation_check=None) -> None:
        metadata_lock = self.metadata_path.with_suffix(
            self.metadata_path.suffix + ".lock"
        )
        with self._lock(
            metadata_lock,
            cancellation_check=cancellation_check,
            exclusive=True,
        ):
            metadata = self.metadata()
            stored_sources = metadata.get("sources", {})
            sources = dict(stored_sources) if isinstance(stored_sources, dict) else {}
            current_record = {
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
            if cached.input_snapshots:
                current_record["inputSnapshots"] = cached.input_snapshots
            sources[cached.region_id] = current_record
            stored_snapshots = metadata.get("snapshots", {})
            snapshots = (
                dict(stored_snapshots) if isinstance(stored_snapshots, dict) else {}
            )
            stored_region_snapshots = snapshots.get(cached.region_id, {})
            region_snapshots = (
                dict(stored_region_snapshots)
                if isinstance(stored_region_snapshots, dict)
                else {}
            )
            region_snapshots[cached.sha256] = dict(current_record)
            snapshots[cached.region_id] = region_snapshots
            serialized = (
                json.dumps(
                    {
                        "schemaVersion": 1,
                        "sources": sources,
                        "snapshots": snapshots,
                    },
                    indent=2,
                    sort_keys=True,
                )
                + "\n"
            )
            temporary = self.metadata_path.with_suffix(
                self.metadata_path.suffix + ".tmp"
            )
            try:
                temporary.write_text(serialized)
                temporary.replace(self.metadata_path)
            finally:
                temporary.unlink(missing_ok=True)

    def _verify_expected_checksum(self, region: SourceRegion, actual_sha256: str) -> None:
        if region.checksum and region.checksum.lower() != actual_sha256.lower():
            raise SourceCacheError(
                f"checksum mismatch for {region.id}: expected {region.checksum}, got {actual_sha256}"
            )

    @contextmanager
    def _lock(
        self,
        lock_path: Path,
        *,
        cancellation_check=None,
        exclusive: bool = True,
        timeout_seconds: float | None = None,
    ):
        deadline = (
            time.monotonic() + timeout_seconds
            if timeout_seconds is not None
            else None
        )
        lock_path.parent.mkdir(parents=True, exist_ok=True)
        fd = os.open(lock_path, os.O_CREAT | os.O_RDWR, 0o600)
        acquired = False
        while not acquired:
            if cancellation_check is not None and cancellation_check():
                os.close(fd)
                raise SourceCacheCancelled("source cache wait was cancelled")
            try:
                mode = fcntl.LOCK_EX if exclusive else fcntl.LOCK_SH
                fcntl.flock(fd, mode | fcntl.LOCK_NB)
                acquired = True
            except BlockingIOError:
                if deadline is not None and time.monotonic() > deadline:
                    os.close(fd)
                    raise SourceCacheError(f"timed out waiting for source cache lock: {lock_path}")
                time.sleep(0.1)
        try:
            yield
        finally:
            fcntl.flock(fd, fcntl.LOCK_UN)
            os.close(fd)


def _content_length(headers) -> int | None:
    value = headers.get("Content-Length") if headers is not None else None
    if value is None:
        return None
    try:
        length = int(value)
    except (TypeError, ValueError) as exc:
        raise SourceCacheStorageError(
            "source response Content-Length is invalid"
        ) from exc
    if length < 0:
        raise SourceCacheStorageError(
            "source response Content-Length is invalid"
        )
    return length


def _content_range(headers) -> tuple[int, int, int] | None:
    value = headers.get("Content-Range") if headers is not None else None
    if value is None:
        return None
    match = re.fullmatch(r"bytes (\d+)-(\d+)/(\d+)", value.strip())
    if match is None:
        raise SourceCacheError("source response Content-Range is invalid")
    start, end, total = (int(part) for part in match.groups())
    if start > end or end >= total:
        raise SourceCacheError("source response Content-Range is invalid")
    return start, end, total


def _response_status(response) -> int | None:
    status = getattr(response, "status", None)
    if status is None and hasattr(response, "getcode"):
        status = response.getcode()
    return status if isinstance(status, int) else None


def _if_range_validator(etag: str | None, last_modified: str | None) -> str | None:
    if etag is not None and not etag.strip().startswith("W/"):
        return etag
    return last_modified


def _raise_if_cancelled(cancellation_check) -> None:
    if cancellation_check is not None and cancellation_check():
        raise SourceCacheCancelled("source cache operation was cancelled")


def _hash_file(path: Path, *, cancellation_check=None) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as file:
        while True:
            _raise_if_cancelled(cancellation_check)
            chunk = file.read(1024 * 1024)
            if not chunk:
                break
            digest.update(chunk)
    _raise_if_cancelled(cancellation_check)
    return digest.hexdigest()


def _optional_text(value: object) -> str | None:
    return value if isinstance(value, str) and value else None


def _file_timestamp(path: Path) -> str:
    return (
        datetime.fromtimestamp(path.stat().st_mtime, timezone.utc)
        .isoformat(timespec="microseconds")
        .replace("+00:00", "Z")
    )


def _parse_timestamp(value: str | None) -> float | None:
    if value is None:
        return None
    try:
        return datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp()
    except ValueError:
        return None
