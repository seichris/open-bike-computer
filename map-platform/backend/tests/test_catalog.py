from __future__ import annotations

import json
import os
import tempfile
import unittest
from dataclasses import replace
from pathlib import Path
from unittest.mock import Mock, patch

from map_platform.artifacts import ArtifactRecord
from map_platform.catalog import (
    CatalogClient,
    CatalogPublicationError,
    artifact_id,
    catalog_delivery_requirements,
    delete_catalog_retention_artifacts,
    map_entry_id,
    publication_payload,
    publish_ready_job,
    retry_ready_publications,
)
from map_platform.jobs import JobRecordEnumerationError, JobStore
from map_platform.worker import expire_ready_jobs
from map_platform.models import (
    Bounds,
    GeometryMode,
    JobStatus,
    MapJob,
    NormalizedGeometry,
    SourceRegion,
)


def ready_job() -> MapJob:
    receipt = "4" * 64
    signer = "5" * 64
    producer = "6" * 64
    image = "7" * 64
    return MapJob(
        job_id="job-catalog-test",
        status=JobStatus.READY,
        request={
            "displayName": "Generated Shanghai Map",
            "target": {
                "renderer": "esp32-fmb",
                "rendererFormatVersion": 3,
            },
        },
        geometry=NormalizedGeometry(
            mode=GeometryMode.CUSTOM_BBOX,
            bounds=Bounds(120.0, 30.0, 121.0, 31.0),
            area_km2=100.0,
            vertex_count=4,
        ),
        source_region=SourceRegion(
            id="china",
            provider="geofabrik",
            name="China",
            url="https://download.invalid/china.osm.pbf",
            bounds=Bounds(70, 10, 140, 55),
        ),
        client_installation_id="installation-test",
        map_id="shanghai-test",
        pack_path="/tmp/shanghai-test.zip",
        pack_bytes=100,
        finished_at="2026-08-25T00:00:00Z",
        artifacts=[
            ArtifactRecord(
                format="zip-stored-v1",
                media_type="application/zip",
                filename="shanghai-test.zip",
                object_key=f"maps/shanghai-test/zip-stored-v1/{'1' * 64}.zip",
                bytes=100,
                sha256="1" * 64,
                manifest_receipt=receipt,
            ),
            ArtifactRecord(
                format="bike-map-stream-v1",
                media_type="application/vnd.openbikecomputer.map-stream",
                filename="shanghai-test.bmap",
                object_key=(
                    f"maps/shanghai-test/bike-map-stream-v1/prod/{signer}/"
                    f"{producer}/{image}/{receipt}.bmap"
                ),
                bytes=120,
                sha256="2" * 64,
                manifest_receipt=receipt,
                signed_manifest_receipt=receipt,
                signature_key_id="prod",
                signature_key_sha256=signer,
                producer_build_sha256=producer,
                producer_image_digest=f"sha256:{image}",
            ),
        ],
    )


def topographic_ready_job() -> MapJob:
    job = ready_job()
    content_receipt = job.artifacts[-1].manifest_receipt
    assert content_receipt is not None
    companion_sha256 = "3" * 64
    job.request["target"]["rendererFormatVersion"] = 4
    job.artifacts.append(
        ArtifactRecord(
            format="topography-ios-v1",
            media_type="application/vnd.bicino.topography+sqlite3",
            filename="shanghai-test.btopo",
            object_key=(
                "maps/shanghai-test/topography-ios-v1/"
                f"{content_receipt}/{companion_sha256}.btopo"
            ),
            bytes=512,
            sha256=companion_sha256,
            manifest_receipt=content_receipt,
            map_content_receipt=content_receipt,
            intermediate_sha256="8" * 64,
            source_policy_sha256="9" * 64,
            attribution_sha256="a" * 64,
        )
    )
    return job


class SuccessfulCatalog:
    channel = "production"

    def finalize(self, job):
        payload = publication_payload(job, self.channel)
        return {
            "publicationId": payload["publicationId"],
            "mapEntryId": payload["mapEntryId"],
            "state": "finalized",
        }


class FailingCatalog:
    channel = "production"

    def finalize(self, job):
        del job
        raise RuntimeError("catalog unavailable with secret value hidden")


class VerifyingArtifactStore:
    catalog_delivery_backed = True

    def __init__(self, *, valid=True):
        self.valid = valid
        self.verified = []

    def verify(self, object_key, *, sha256, expected_bytes):
        self.verified.append((object_key, sha256, expected_bytes))
        return self.valid


class RetentionArtifactStore:
    catalog_delivery_backed = True

    def __init__(self, object_keys):
        self.object_keys = set(object_keys)
        self.deleted = []

    def delete(self, object_key):
        self.deleted.append(object_key)
        return self.object_keys.discard(object_key) is None

    def absent(self, object_key):
        return object_key not in self.object_keys


class RetentionCatalog:
    channel = "production"

    def __init__(self, authorizations):
        self.authorizations = authorizations
        self.claimed = []
        self.confirmed = []

    def retention_authorizations(self, *, maximum_artifacts):
        return self.authorizations[:maximum_artifacts]

    def claim_retention_deletion(self, authorization):
        self.claimed.append(authorization["artifactId"])
        return {
            **authorization,
            "leaseId": "retention_lease_v1_" + "a" * 32,
        }

    def confirm_retention_deletion(self, authorization):
        self.confirmed.append(authorization["artifactId"])
        return {"artifactId": authorization["artifactId"], "state": "deleted"}


class CatalogTests(unittest.TestCase):
    def test_catalog_identity_is_exact_and_independent_of_user_label(self):
        job = ready_job()
        first = map_entry_id(job)
        job.user_label = "My Better Map Name"
        self.assertEqual(map_entry_id(job), first)
        payload = publication_payload(job, "production")
        self.assertEqual(payload["canonicalName"], "Generated Shanghai Map")
        self.assertEqual(payload["features"], ["3d-buildings", "street-labels"])
        self.assertEqual(payload["mapEntryId"], first)
        self.assertEqual(
            [value["format"] for value in payload["artifacts"]],
            ["bike-map-stream-v1", "zip-stored-v1"],
        )
        self.assertEqual(
            payload["artifacts"][0]["readerRequirements"],
            {
                "schemaVersion": 1,
                "streamFormat": "bike-map-stream-v1",
                "manifestSchemaVersion": 1,
                "renderer": "esp32-fmb",
                "rendererFormatVersion": 3,
                "requiredFeatures": ["3d-buildings", "street-labels"],
            },
        )
        self.assertEqual(
            artifact_id(job.artifacts[0]),
            "artifact_v1_" + "ERERERERERERERERERERERERERERERERERERERERERE",
        )

    def test_catalog_identity_prefers_unsigned_zip_manifest_receipt(self):
        job = ready_job()
        job.artifacts[0] = replace(
            job.artifacts[0],
            manifest_receipt="8" * 64,
        )
        first = map_entry_id(job)
        job.artifacts[1] = replace(
            job.artifacts[1],
            manifest_receipt="9" * 64,
        )
        self.assertEqual(map_entry_id(job), first)

    def test_target_five_catalog_requires_cumulative_poi_features(self):
        job = ready_job()
        job.request["target"]["rendererFormatVersion"] = 5
        job.request["target"]["requestedFeatures"] = ["3d-buildings", "map-pois", "street-labels"]

        payload = publication_payload(job, "production")

        self.assertEqual(
            payload["features"],
            ["3d-buildings", "map-pois", "street-labels"],
        )
        self.assertEqual(
            payload["artifacts"][0]["readerRequirements"]["requiredFeatures"],
            ["3d-buildings", "map-pois", "street-labels"],
        )

    def test_topographic_publication_requires_one_exact_companion(self):
        job = topographic_ready_job()
        payload = publication_payload(job, "development")
        self.assertEqual(
            payload["features"],
            ["3d-buildings", "contours", "street-labels"],
        )
        companion = next(
            artifact
            for artifact in payload["artifacts"]
            if artifact["format"] == "topography-ios-v1"
        )
        self.assertEqual(
            companion["companionRequirements"],
            {
                "schemaVersion": 1,
                "role": "topography-ios-v1",
                "mapContentReceipt": payload["contentReceipt"],
                "mapId": "shanghai-test",
                "profileVersion": 1,
                "intermediateSha256": "8" * 64,
                "sourcePolicySha256": "9" * 64,
                "attributionSha256": "a" * 64,
            },
        )

        missing = topographic_ready_job()
        missing.artifacts = [
            artifact
            for artifact in missing.artifacts
            if artifact.format != "topography-ios-v1"
        ]
        with self.assertRaisesRegex(
            CatalogPublicationError,
            "requires one exact companion",
        ):
            publication_payload(missing, "development")

        mismatched = topographic_ready_job()
        companion_index = next(
            index
            for index, artifact in enumerate(mismatched.artifacts)
            if artifact.format == "topography-ios-v1"
        )
        mismatched.artifacts[companion_index] = replace(
            mismatched.artifacts[companion_index],
            object_key=(
                "maps/shanghai-test/topography-ios-v1/"
                f"{'f' * 64}/{'3' * 64}.btopo"
            ),
            map_content_receipt="f" * 64,
        )
        with self.assertRaisesRegex(
            CatalogPublicationError,
            "requires one exact companion",
        ):
            publication_payload(mismatched, "development")

        non_topographic = topographic_ready_job()
        non_topographic.request["target"]["rendererFormatVersion"] = 3
        with self.assertRaisesRegex(
            CatalogPublicationError,
            "non-topographic map contains a companion",
        ):
            publication_payload(non_topographic, "development")

    def test_stream_reader_features_come_from_the_signed_files(self):
        def required_features(recorded, *, terrain_profile=2):
            job = topographic_ready_job()
            if terrain_profile is not None:
                job.request["target"]["terrainProfileVersion"] = terrain_profile
            if recorded is not None:
                job.artifact_metrics = {"streamReaderFeatures": recorded}
            payload = publication_payload(job, "development")
            self.assertEqual(
                payload["features"], ["3d-buildings", "contours", "street-labels"],
            )
            stream = next(
                artifact
                for artifact in payload["artifacts"]
                if artifact["format"] == "bike-map-stream-v1"
            )
            return stream["readerRequirements"]["requiredFeatures"]

        shaded = ["3d-buildings", "contours", "fine-hillshade", "street-labels"]
        unshaded = ["3d-buildings", "contours", "street-labels"]
        # Profile 2 with terrain ships .fmh files and still requires the reader.
        self.assertEqual(required_features(shaded), shaded)
        # Profile 2 over an area without terrain ships no .fmh, so the app's
        # manifest-derived requirements, and the catalog's, omit it.
        self.assertEqual(required_features(unshaded), unshaded)
        # Maps produced before the metric keep the request-derived declaration.
        self.assertEqual(required_features(None), shaded)
        self.assertEqual(required_features(None, terrain_profile=1), unshaded)
        self.assertEqual(required_features(None, terrain_profile=None), unshaded)
        with self.assertRaisesRegex(
            CatalogPublicationError,
            "reader features do not match the map descriptor",
        ):
            required_features(["3d-buildings", "fine-hillshade", "street-labels"])
        for invalid in (
            "contours",
            ["street-labels", "contours", "3d-buildings"],
            ["3d-buildings", "contours", "contours", "street-labels"],
            ["3d-buildings", "Contours", "street-labels"],
            [*unshaded, *(f"x{index:02d}" for index in range(30))],
        ):
            with self.subTest(invalid=invalid), self.assertRaisesRegex(
                CatalogPublicationError,
                "recorded map stream reader features are invalid",
            ):
                required_features(invalid)

    def test_ready_publication_is_persisted_without_changing_artifacts(self):
        with tempfile.TemporaryDirectory() as tmp:
            store = JobStore(Path(tmp) / "jobs")
            original = ready_job()
            store.save(original)
            artifact_store = VerifyingArtifactStore()
            published = publish_ready_job(
                store,
                SuccessfulCatalog(),
                original.job_id,
                artifact_store=artifact_store,
            )
            self.assertEqual(published.status, JobStatus.READY)
            self.assertEqual(published.catalog_publication_state, "finalized")
            self.assertEqual(published.catalog_map_entry_id, map_entry_id(original))
            self.assertEqual(published.artifacts, original.artifacts)
            self.assertEqual(len(artifact_store.verified), len(original.artifacts))

            round_trip = MapJob.from_dict(
                json.loads(json.dumps(published.to_dict(include_internal=True)))
            )
            self.assertEqual(round_trip.catalog_publication_state, "finalized")
            self.assertEqual(round_trip.catalog_map_entry_id, published.catalog_map_entry_id)

    def test_catalog_failure_never_demotes_ready_map(self):
        with tempfile.TemporaryDirectory() as tmp:
            store = JobStore(Path(tmp) / "jobs")
            store.save(ready_job())
            result = publish_ready_job(
                store,
                FailingCatalog(),
                "job-catalog-test",
                artifact_store=VerifyingArtifactStore(),
            )
            self.assertEqual(result.status, JobStatus.READY)
            self.assertEqual(result.catalog_publication_state, "failed")
            self.assertEqual(result.catalog_publication_attempts, 1)
            self.assertNotIn("secret value", result.catalog_publication_error)

    def test_legacy_ready_map_without_target_fails_closed(self):
        with tempfile.TemporaryDirectory() as tmp:
            store = JobStore(Path(tmp) / "jobs")
            legacy = ready_job()
            legacy.request.pop("target")
            store.save(legacy)
            catalog = SuccessfulCatalog()
            catalog.finalize = Mock(wraps=catalog.finalize)

            result = publish_ready_job(
                store,
                catalog,
                legacy.job_id,
                artifact_store=VerifyingArtifactStore(),
            )

            self.assertEqual(result.status, JobStatus.READY)
            self.assertIsNone(result.catalog_publication_state)
            self.assertIn("preflight failed", result.catalog_publication_error)
            self.assertEqual(result.catalog_publication_attempts, 1)
            catalog.finalize.assert_not_called()

    def test_legacy_ready_map_does_not_starve_catalogable_retry(self):
        with tempfile.TemporaryDirectory() as tmp:
            store = JobStore(Path(tmp) / "jobs")
            legacy = ready_job()
            legacy.job_id = "job-legacy"
            legacy.request.pop("target")
            legacy.finished_at = "2026-08-24T00:00:00Z"
            catalogable = ready_job()
            catalogable.job_id = "job-current"
            catalogable.finished_at = "2026-08-25T00:00:00Z"
            store.save(legacy)
            store.save(catalogable)

            result = retry_ready_publications(
                store,
                SuccessfulCatalog(),
                artifact_store=VerifyingArtifactStore(),
                maximum_jobs=1,
            )

            self.assertEqual(
                result,
                {"attempted": 1, "finalized": 1, "failed": 0},
            )
            self.assertIsNone(
                store.get(legacy.job_id).catalog_publication_state
            )
            self.assertEqual(
                store.get(catalogable.job_id).catalog_publication_state,
                "finalized",
            )

    def test_catalog_never_finalizes_without_every_shared_artifact(self):
        with tempfile.TemporaryDirectory() as tmp:
            store = JobStore(Path(tmp) / "jobs")
            store.save(ready_job())
            catalog = SuccessfulCatalog()
            catalog.finalize = Mock(wraps=catalog.finalize)
            result = publish_ready_job(
                store,
                catalog,
                "job-catalog-test",
                artifact_store=VerifyingArtifactStore(valid=False),
            )
            self.assertEqual(result.status, JobStatus.READY)
            self.assertIsNone(result.catalog_publication_state)
            self.assertIn("preflight failed", result.catalog_publication_error)
            catalog.finalize.assert_not_called()

    def test_definite_preflight_failure_cannot_start_a_publication_after_expiry(self):
        with tempfile.TemporaryDirectory() as tmp:
            store = JobStore(Path(tmp) / "jobs")
            job = ready_job()
            job.finished_at = "2020-01-01T00:00:00Z"
            job.pack_path = None
            store.save(job)
            storage = RetentionArtifactStore([a.object_key for a in job.artifacts])
            storage.verify = Mock(return_value=False)
            client = SuccessfulCatalog()
            client.finalize = Mock(wraps=client.finalize)
            publish_ready_job(store, client, job.job_id, artifact_store=storage)
            expire_ready_jobs(store, older_than_days=1, artifact_store=storage)
            self.assertEqual(storage.object_keys, set())
            self.assertEqual(retry_ready_publications(
                store, client, artifact_store=storage
            )["attempted"], 0)
            client.finalize.assert_not_called()

    def test_lost_reply_survives_expiry_and_replays_exact_publication(self):
        with tempfile.TemporaryDirectory() as tmp:
            store = JobStore(Path(tmp) / "jobs")
            job = ready_job()
            job.finished_at = "2020-01-01T00:00:00Z"
            job.pack_path = None
            store.save(job)
            storage = RetentionArtifactStore([a.object_key for a in job.artifacts])
            storage.verify = lambda key, **kwargs: key in storage.object_keys
            requests = []
            class TimeoutOnce(SuccessfulCatalog):
                def finalize(self, snapshot):
                    requests.append(publication_payload(snapshot, self.channel))
                    result = super().finalize(snapshot)
                    if len(requests) == 1:
                        raise TimeoutError()
                    return result
            client = TimeoutOnce()
            failed = publish_ready_job(store, client, job.job_id, artifact_store=storage)
            self.assertEqual(failed.catalog_publication_state, "failed")
            self.assertEqual(failed.catalog_publication_id, requests[0]["publicationId"])
            expire_ready_jobs(store, older_than_days=1, artifact_store=storage)
            self.assertEqual(storage.deleted, [])
            unavailable = VerifyingArtifactStore(valid=False)
            again = publish_ready_job(store, client, job.job_id, artifact_store=unavailable)
            self.assertEqual(again.catalog_publication_state, "failed")
            self.assertEqual(len(requests), 1)
            self.assertEqual(retry_ready_publications(
                store, client, artifact_store=storage
            )["finalized"], 1)
            self.assertEqual(requests[0], requests[1])
            self.assertEqual(store.get(job.job_id).status, JobStatus.EXPIRED)

    def test_late_failure_cannot_overwrite_publication_or_label(self):
        with tempfile.TemporaryDirectory() as tmp:
            store = JobStore(Path(tmp) / "jobs")
            job = ready_job()
            store.save(job)
            storage = VerifyingArtifactStore()
            class LateFailure(SuccessfulCatalog):
                def finalize(self, snapshot):
                    store.update_user_label(job.job_id, "New name")
                    publish_ready_job(store, SuccessfulCatalog(), job.job_id, artifact_store=storage)
                    raise TimeoutError()
            result = publish_ready_job(store, LateFailure(), job.job_id, artifact_store=storage)
            self.assertEqual(result.catalog_publication_state, "finalized")
            self.assertEqual(result.user_label, "New name")

    def test_retention_respects_pending_put_and_unreadable_jobs(self):
        with tempfile.TemporaryDirectory() as tmp:
            store = JobStore(Path(tmp) / "jobs")
            job = ready_job()
            job.status = JobStatus.EXPIRED
            job.catalog_publication_state = "finalized"
            store.save(job)
            artifact = job.artifacts[0]
            catalog = RetentionCatalog([{
                "artifactId": artifact_id(artifact), "bucketSlot": "production",
                "objectKey": artifact.object_key, "bytes": artifact.bytes,
                "sha256": artifact.sha256, "authorizationExpiresAt": "2999-01-01T00:00:00Z",
            }])
            storage = RetentionArtifactStore([])
            writer = replace(job, job_id="writer", status=JobStatus.PACKAGING,
                             worker_id="w", artifacts=[], catalog_publication_state=None)
            store.save(writer)
            with store.artifact_publication_lease(writer.job_id, artifact.object_key, worker_id="w"):
                storage.object_keys.add(artifact.object_key)
            self.assertEqual(delete_catalog_retention_artifacts(
                store, catalog, storage, maximum_artifacts=1
            )["deferred"], 1)
            (store.root / "writer.json").write_text("{")
            with self.assertRaises(JobRecordEnumerationError):
                delete_catalog_retention_artifacts(store, catalog, storage, maximum_artifacts=1)
            self.assertEqual(catalog.claimed, [])
            self.assertIn(artifact.object_key, storage.object_keys)

    def test_catalog_retention_deletes_only_expired_finalized_local_artifacts(self):
        with tempfile.TemporaryDirectory() as tmp:
            store = JobStore(Path(tmp) / "jobs")
            job = ready_job()
            job.status = JobStatus.EXPIRED
            job.catalog_publication_state = "finalized"
            store.save(job)
            artifact = job.artifacts[0]
            authorization = {
                "artifactId": artifact_id(artifact),
                "bucketSlot": "production",
                "objectKey": artifact.object_key,
                "bytes": artifact.bytes,
                "sha256": artifact.sha256,
                "authorizationExpiresAt": "2999-01-01T00:00:00Z",
            }
            catalog = RetentionCatalog([authorization])
            artifact_store = RetentionArtifactStore([artifact.object_key])

            result = delete_catalog_retention_artifacts(
                store,
                catalog,
                artifact_store,
                maximum_artifacts=10,
            )

            self.assertEqual(
                result,
                {"authorized": 1, "deleted": 1, "deferred": 0},
            )
            self.assertEqual(artifact_store.deleted, [artifact.object_key])
            self.assertEqual(catalog.claimed, [artifact_id(artifact)])
            self.assertEqual(catalog.confirmed, [artifact_id(artifact)])

            live = ready_job()
            live.job_id = "job-live-retention"
            live.artifacts = [live.artifacts[1]]
            live.catalog_publication_state = "finalized"
            store.save(live)
            protected = live.artifacts[0]
            protected_authorization = {
                "artifactId": artifact_id(protected),
                "bucketSlot": "production",
                "objectKey": protected.object_key,
                "bytes": protected.bytes,
                "sha256": protected.sha256,
                "authorizationExpiresAt": "2999-01-01T00:00:00Z",
            }
            protected_catalog = RetentionCatalog([protected_authorization])
            protected_store = RetentionArtifactStore([protected.object_key])
            self.assertEqual(
                delete_catalog_retention_artifacts(
                    store,
                    protected_catalog,
                    protected_store,
                    maximum_artifacts=10,
                ),
                {"authorized": 1, "deleted": 0, "deferred": 1},
            )
            self.assertEqual(protected_store.deleted, [])
            self.assertEqual(protected_catalog.claimed, [])
            self.assertEqual(protected_catalog.confirmed, [])

    def test_catalog_client_requires_https_and_long_service_secret(self):
        with self.assertRaisesRegex(ValueError, "HTTPS origin"):
            CatalogClient("http://maps.invalid", "development", "dev", "x" * 32)
        with self.assertRaisesRegex(ValueError, "at least 32 bytes"):
            CatalogClient("https://maps.invalid", "development", "dev", "short")

    def test_catalog_client_sends_an_explicit_service_user_agent(self):
        response = Mock()
        response.read.return_value = b"{}"
        response.__enter__ = Mock(return_value=response)
        response.__exit__ = Mock(return_value=None)
        client = CatalogClient(
            "https://maps.invalid",
            "development",
            "dev",
            "x" * 32,
        )

        with patch("map_platform.catalog.urlopen", return_value=response) as open_url:
            self.assertEqual(
                client._request("/v1/internal/test", {}, idempotency_key="test"),
                {},
            )

        request = open_url.call_args.args[0]
        self.assertEqual(request.get_header("User-agent"), "BicinoMapPlatform/1.0")

    def test_attachment_request_keys_fit_service_auth_and_preserve_identity(self):
        response = Mock()
        response.read.return_value = b"{}"
        response.__enter__ = Mock(return_value=response)
        response.__exit__ = Mock(return_value=None)
        client = CatalogClient("https://maps.invalid", "development", "dev", "x" * 32)

        def request_key(publication, credential, alias=None):
            with patch("map_platform.catalog.urlopen", return_value=response) as open_url:
                client.attach_library(
                    publication_id_value=publication,
                    library_credential=credential,
                    alias=alias,
                )
            request = open_url.call_args.args[0]
            key = request.get_header("X-catalog-idempotency-key")
            # Match the catalog Worker's verifyServiceRequest header contract.
            self.assertRegex(key, r"\A[A-Za-z0-9._:-]{8,128}\Z")
            return key

        for channel in ("development", "production"):
            with self.subTest(channel=channel):
                publication = publication_payload(ready_job(), channel)["publicationId"]
                first = request_key(publication, "a" * 64)
                self.assertEqual(first, request_key(publication, "a" * 64, "New alias"))
                self.assertNotEqual(first, request_key(publication, "b" * 64))
                self.assertNotEqual(first, request_key(publication + "-other", "a" * 64))
        request_key("p" * 128, "a" * 128)

    def test_catalog_delivery_identity_only_accepts_complete_firmware_tuple(self):
        with patch.dict(
            os.environ,
            {"MAP_PLATFORM_CATALOG_REQUIRED_FIRMWARE_VERSION": "1.2.3"},
            clear=True,
        ):
            with self.assertRaisesRegex(
                CatalogPublicationError,
                "identity is incomplete",
            ):
                catalog_delivery_requirements("production")
        with patch.dict(
            os.environ,
            {
                "MAP_PLATFORM_CATALOG_REQUIRED_FIRMWARE_VERSION": "1.2.3",
                "MAP_PLATFORM_CATALOG_REQUIRED_FIRMWARE_BUILD": "123",
                "MAP_PLATFORM_CATALOG_REQUIRED_FIRMWARE_GIT_SHA": "a" * 40,
            },
            clear=True,
        ):
            self.assertEqual(
                catalog_delivery_requirements("production")
                ["requiredFirmwareBuild"],
                123,
            )


if __name__ == "__main__":
    unittest.main()
