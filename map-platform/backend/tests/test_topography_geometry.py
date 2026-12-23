import hashlib
import importlib.util
import json
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import unittest
import zipfile
from copy import deepcopy
from pathlib import Path
from unittest.mock import patch

from cryptography.hazmat.primitives.asymmetric import ec
from shapely.geometry import box, mapping

from map_platform.artifacts import (
    ArtifactRecord, FileSystemArtifactStore, ZIP_MEDIA_TYPE, ZIP_STORED_FORMAT, zip_object_key,
)
from map_platform.building_scope import BuildingScopeError
from map_platform.topography_artifacts import encode_contour_section
from map_platform.topography_companion import (
    TopographyCompanionAdmissionError,
    validate_companion,
    write_companion,
)
from map_platform.topography_geometry import compile_contours
from map_platform.topography_pack import assemble_topographic_pack
from map_platform.topography_pipeline import canonical_bytes as topography_canonical_bytes
from map_platform.map_artifact_validation import validate_fmb5
from map_platform.map_signing import P256MapArtifactSigner
from map_platform.map_stream import write_map_stream_artifact
from map_platform.manifest import PipelineMetadata, build_manifest, write_pack_archive
from map_platform.models import Bounds, GeometryMode, JobStatus, MapJob, NormalizedGeometry, SourceRegion
from map_platform.pipeline import MapBuildPipeline, PipelinePaths, validate_final_assembly_artifact
from tests.map_label_fixtures import (
    building_pages_fmd1,
    one_building_fmb4,
    one_label_fma1,
    repeated_building_fmb4,
)


@unittest.skipUnless(importlib.util.find_spec("rasterio"), "topography native dependencies required")
class TopographyGeometryTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.sample = {
            "kind": "bicino-contour-evidence-v1", "workingCrs": "EPSG:3857",
            "verticalDatum": "EPSG:3855", "minorIntervalM": 20, "indexIntervalM": 100,
            "boundsE7": [-1000000, -1000000, 1000000, 1000000], "noDataMillionths": 0,
            "qualityMode": "standard-20m-v1", "surfaceModel": "dsm",
            "horizontalCrs": "EPSG:4326", "sourcePixels": {"fixture": 1},
            "gridSize": [2, 2], "sources": [], "inputs": [], "sourcePolicySha256": "a" * 64,
            "contours": [{"elevationM": 100, "index": True, "pointsMm": [[-1000000, 2000000], [6000000, 2000000]]}],
        }
        self.selection = mapping(box(-0.09, -0.09, 0.09, 0.09))

    def test_shared_boundary_endpoints_and_bounded_segments(self):
        compiled = compile_contours(self.sample, self.selection)
        self.assertEqual(set(compiled.sections), {(-1, 0), (0, 0), (1, 0)})
        left = compiled.sections[0, 0].contours[0]
        right = compiled.sections[1, 0].contours[0]
        self.assertIn((4096, 2000), left.points)
        self.assertIn((0, 2000), right.points)
        for section in compiled.sections.values():
            encode_contour_section(section)
        self.assertEqual(compiled, compile_contours(self.sample, self.selection))

    def test_coincident_boundary_line_has_one_owner(self):
        self.sample["contours"][0]["pointsMm"] = [[4096000, 1000000], [4096000, 3000000]]
        compiled = compile_contours(self.sample, self.selection)
        self.assertEqual(set(compiled.sections), {(1, 0)})
        self.assertTrue(all(x == 0 for x, _ in compiled.sections[1, 0].contours[0].points))

    def test_polygon_hole_clips_without_bridge(self):
        selected = box(-0.09, -0.09, 0.09, 0.09).difference(box(0.01, 0.01, 0.03, 0.03))
        compiled = compile_contours(self.sample, mapping(selected))
        for (bx, _), section in compiled.sections.items():
            for record in section.contours:
                xs = [bx * 4096 + x for x, _ in record.points]
                self.assertFalse(min(xs) < 1113 and max(xs) > 3340)
                self.assertFalse(any(1114 < x < 3339 for x in xs))

    def test_axis_aligned_route_corridor_and_insufficient_mosaic(self):
        route = {"type": "LineString", "coordinates": [[0.02, -0.02], [0.02, 0.04]]}
        compiled = compile_contours(self.sample, route, corridor_width_m=200)
        self.assertGreater(compiled.record_count, 0)
        for (bx, _), section in compiled.sections.items():
            for record in section.contours:
                self.assertTrue(all(2126 <= bx * 4096 + x <= 2327 for x, _ in record.points))
        with self.assertRaises(ValueError):
            compile_contours(self.sample, route, corridor_width_m=50000)

    def test_cancellation_does_not_return_partial_content(self):
        def cancelled():
            raise InterruptedError("cancelled")
        with self.assertRaises(InterruptedError):
            compile_contours(self.sample, self.selection, cancel=cancelled)

    def test_dense_intermediate_above_previous_point_limit_is_accepted(self):
        # The line is inside the sampled bounds but outside this selection.
        # It exercises the input budget without creating a huge device block.
        self.sample["contours"][0]["pointsMm"] = [
            [5_000_000 if index % 2 else 6_000_000, 10_500_000]
            for index in range(200_001)
        ]
        self.assertEqual(compile_contours(self.sample, self.selection).point_count, 0)

    def test_compiled_point_budget_still_rejects_oversized_output(self):
        with patch("map_platform.topography_geometry.MAX_COMPILED_POINTS", 1):
            with self.assertRaisesRegex(ValueError, "compiled contours exceed"):
                compile_contours(self.sample, self.selection)

    def test_intermediate_record_budget_matches_extraction(self):
        self.sample["contours"].append(dict(self.sample["contours"][0]))
        with patch("map_platform.topography_geometry.MAX_CONTOUR_RECORDS", 1):
            with self.assertRaisesRegex(ValueError, "oversized contour intermediate"):
                compile_contours(self.sample, self.selection)

    def test_pack_preserves_vector_input_and_adds_terrain_only_blocks(self):
        source = self.root / "source"
        block = source / "VECTMAP/test-map/+000+000/0_0.fmb"
        block.parent.mkdir(parents=True)
        block.write_bytes(one_building_fmb4())
        font = source / "VECTMAP/test-map/assets/street-labels.fma"
        font.parent.mkdir()
        font.write_bytes(one_label_fma1())
        compiled = compile_contours(self.sample, self.selection)
        output = self.root / "pair"
        receipt = assemble_topographic_pack(source, output, "test-map", compiled, self.sample, b"Test fixture notices only\n")
        self.assertEqual(block.read_bytes(), one_building_fmb4())
        self.assertEqual(receipt["buildingCount"], 1)
        self.assertEqual(receipt["recordCount"], compiled.record_count)
        self.assertEqual(receipt["pointCount"], compiled.point_count)
        self.assertFalse(receipt["productionEligible"])
        self.assertTrue((output / "topography-receipt.json").is_file())
        outputs = list((output / "device").rglob("*.fmb"))
        self.assertEqual(len(outputs), 3)
        self.assertEqual(sum(validate_fmb5(path).building_records for path in outputs), 1)
        self.assertFalse(list((output / "device").rglob("*.btopo")))
        with self.assertRaises(FileExistsError):
            assemble_topographic_pack(source, output, "test-map", compiled, self.sample, b"Test notices\n")

    def test_generated_terrain_receipt_survives_full_packaging(self):
        import base64
        from map_platform.terrain import ALGORITHM, encode_grid
        self.sample["terrainAlgorithm"] = ALGORITHM
        self.sample["terrainGrids"] = [base64.b64encode(encode_grid(0, 0, [(100, 180, 0)] * 1089)).decode()]
        self.test_generated_topography_receipt_survives_full_packaging()
        self.assertEqual(len(list((self.root / "pair/device").rglob("*.fme"))), 1)

    def test_fine_hillshade_survives_full_packaging(self):
        import base64
        from types import SimpleNamespace
        import numpy as np
        from map_platform.fine_hillshade import ALGORITHM as SHADE_ALGORITHM, grids_from_terrain, validate_shade
        from map_platform.terrain import ALGORITHM, grids_from_mosaic

        grid = SimpleNamespace(crs="EPSG:3857", left=-1024, top=6144, resolution=32)
        mosaic = np.tile(np.arange(224, dtype="float32") * 8 + 100, (224, 1))
        coarse = grids_from_mosaic(mosaic, grid, [0.001, 0.001, 0.03, 0.03])
        self.sample.update(terrainAlgorithm=ALGORITHM, terrainGrids=coarse,
                           hillshadeAlgorithm=SHADE_ALGORITHM,
                           hillshadeGrids=list(grids_from_terrain(mosaic, grid, coarse, lambda: None)))
        self.test_generated_topography_receipt_survives_full_packaging()
        shades = list((self.root / "pair/device").rglob("*.fmh"))
        self.assertEqual(len(shades), 1)
        self.assertEqual(validate_shade(shades[0].read_bytes()), (0, 0))
        self.assertIn(base64.b64decode(self.sample["hillshadeGrids"][0]),
                      (self.root / "topography.bmap").read_bytes())
        self.assertEqual(self.published_reader_features(),
                         ["3d-buildings", "contours", "fine-hillshade", "street-labels"])
        # Shade planes follow terrain files exactly and only in profile 2.
        device = self.root / "pair/device"
        job = deepcopy(self.packaged_job)
        job.request["target"]["terrainProfileVersion"] = 1
        with self.assertRaisesRegex(ValueError, "require terrain profile 2"):
            build_manifest(job, device, PipelineMetadata(), topography=self.receipt)
        shades[0].unlink()
        with self.assertRaisesRegex(ValueError, "do not match the terrain files"):
            build_manifest(self.packaged_job, device, PipelineMetadata(), topography=self.receipt)

    def test_building_pages_survive_full_packaging(self):
        from map_platform.map_artifact_validation import validate_fmd1

        self.building_pages = True
        self.test_generated_topography_receipt_survives_full_packaging()
        device = self.root / "pair/device"
        pages = list(device.rglob("*.fmd"))
        self.assertEqual([path.name for path in pages], ["0_0.fmd"])
        self.assertEqual(pages[0].read_bytes(), building_pages_fmd1((3, 2)))
        self.assertEqual(validate_fmd1(pages[0].read_bytes()).building_records, 5)
        self.assertEqual(self.receipt["buildingCount"], 5)
        self.assertEqual(validate_fmb5(pages[0].with_suffix(".fmb")).building_records, 0)
        self.assertEqual(
            self.published_reader_features(),
            ["3d-buildings", "building-pages", "contours", "street-labels"],
        )
        # Production packaging (no building-pages permission) refuses pages.
        with self.assertRaisesRegex(ValueError, "building-pages feature"):
            build_manifest(self.packaged_job, device, PipelineMetadata(), topography=self.receipt)

    def test_fine_hillshade_without_terrain_packs_like_profile_one(self):
        # An all-void or offshore DEM sample yields no terrain or shade grids.
        self.package_fine_hillshade_without_terrain([], [])

    def test_fine_hillshade_clipped_to_no_terrain_packs_like_profile_one(self):
        # A terrain block whose valid nodes all lie outside the selection
        # clips to no data; its shade plane is dropped with it.
        import base64
        from map_platform.fine_hillshade import SIDE, encode_shade
        from map_platform.terrain import encode_grid
        self.package_fine_hillshade_without_terrain(
            [base64.b64encode(encode_grid(5, 0, [(100, 180, 0)] * 1089)).decode()],
            [base64.b64encode(encode_shade(5, 0, bytes([128]) * (SIDE * SIDE))).decode()],
        )

    def test_fine_hillshade_still_requires_a_shade_plane_for_shipped_terrain(self):
        import base64
        from map_platform.fine_hillshade import ALGORITHM as SHADE_ALGORITHM
        from map_platform.terrain import ALGORITHM, encode_grid
        source = self.root / "source"
        font = source / "VECTMAP/test-map/assets/street-labels.fma"
        font.parent.mkdir(parents=True)
        font.write_bytes(one_label_fma1())
        self.sample.update(
            terrainAlgorithm=ALGORITHM,
            terrainGrids=[base64.b64encode(encode_grid(0, 0, [(100, 180, 0)] * 1089)).decode()],
            hillshadeAlgorithm=SHADE_ALGORITHM, hillshadeGrids=[],
        )
        with self.assertRaisesRegex(ValueError, "fine hillshade requires terrain coverage"):
            assemble_topographic_pack(source, self.root / "pair", "test-map",
                                      compile_contours(self.sample, self.selection),
                                      self.sample, b"Test fixture notices only\n")
        self.assertFalse((self.root / "pair").exists())

    def package_fine_hillshade_without_terrain(self, terrain_grids, hillshade_grids):
        from map_platform.fine_hillshade import ALGORITHM as SHADE_ALGORITHM
        from map_platform.terrain import ALGORITHM
        self.sample.update(terrainAlgorithm=ALGORITHM, terrainGrids=terrain_grids,
                           hillshadeAlgorithm=SHADE_ALGORITHM, hillshadeGrids=hillshade_grids)
        self.test_generated_topography_receipt_survives_full_packaging()
        device = self.root / "pair/device"
        self.assertFalse(list(device.rglob("*.fme")))
        self.assertFalse(list(device.rglob("*.fmh")))
        self.assertEqual(self.packaged_job.request["target"]["terrainProfileVersion"], 2)
        self.assertEqual(self.published_reader_features(),
                         ["3d-buildings", "contours", "street-labels"])

    def published_reader_features(self):
        """Catalog requiredFeatures, checked against the signed stream as the app does."""
        import json
        from map_platform.catalog import publication_payload
        from map_platform.map_stream import FIXED_HEADER_BYTES, MapStreamHeader, stream_reader_features
        stream_record = next(artifact for artifact in self.packaged.artifacts
                             if artifact.format == "bike-map-stream-v1")
        stream = FileSystemArtifactStore(self.root / "artifacts").local_path(stream_record.object_key).read_bytes()
        header = MapStreamHeader.decode(stream[:FIXED_HEADER_BYTES])
        signed_manifest = json.loads(stream[FIXED_HEADER_BYTES:FIXED_HEADER_BYTES + header.manifest_bytes])
        self.assertEqual(self.packaged.artifact_metrics["streamReaderFeatures"],
                         list(stream_reader_features(signed_manifest)))
        # The worker persists the build result's metrics with the READY job;
        # publication reads them back from the job store.
        from map_platform.jobs import JobStore
        store = JobStore(self.root / "jobs")
        store.save(deepcopy(self.packaged_job))
        store.update_status(
            self.packaged_job.job_id, JobStatus.READY, map_id="test-map",
            artifacts=list(self.packaged.artifacts),
            artifact_metrics=self.packaged.artifact_metrics, finished=True,
        )
        job = store.get(self.packaged_job.job_id)
        payload = publication_payload(job, "development")
        self.assertEqual(payload["features"], ["3d-buildings", "contours", "street-labels"])
        published = next(artifact for artifact in payload["artifacts"]
                         if artifact["format"] == "bike-map-stream-v1")
        required = published["readerRequirements"]["requiredFeatures"]
        self.assertEqual(required, list(stream_reader_features(signed_manifest)))
        return required

    def test_generated_topography_receipt_survives_full_packaging(self):
        self.sample["sources"] = [{
            "sourceId": "fixture", "datasetRelease": "test-release",
            "termsUrl": "https://example.invalid/terms",
            "attributionUrl": "https://example.invalid/attribution",
            "accessReviewedAt": "2026-09-24",
        }]
        self.sample["inputs"] = [{"sourceId": "fixture", "cell": [0, 0], "sha256": "b" * 64}]
        source = self.root / "source"
        block = source / "VECTMAP/test-map/+000+000/0_0.fmb"
        block.parent.mkdir(parents=True)
        if getattr(self, "building_pages", False):
            block.write_bytes(repeated_building_fmb4(0))
            block.with_suffix(".fmd").write_bytes(building_pages_fmd1((3, 2)))
        else:
            block.write_bytes(one_building_fmb4())
        font = source / "VECTMAP/test-map/assets/street-labels.fma"
        font.parent.mkdir()
        font.write_bytes(one_label_fma1())
        output = self.root / "pair"
        notice = b"Test fixture notices only\n"
        receipt = assemble_topographic_pack(
            source, output, "test-map", compile_contours(self.sample, self.selection), self.sample, notice,
        )
        self.receipt = receipt
        device = output / "device"
        license_dir = device / "LICENSES"
        license_dir.mkdir()
        (license_dir / "Elevation-Sources.txt").write_bytes(notice)
        job = MapJob(
            job_id="topography-test", status=JobStatus.QUEUED,
            request={"target": {"renderer": "esp32-fmb", "rendererFormatVersion": 4},
                     "labels": {"profileVersion": 1, "preferredLanguages": ["en"],
                                "internationalFallback": "en"}},
            geometry=NormalizedGeometry(mode=GeometryMode.CUSTOM_BBOX,
                                        bounds=Bounds(-.09, -.09, .09, .09),
                                        area_km2=400, vertex_count=4),
            source_region=SourceRegion(id="fixture", provider="test", name="Fixture",
                                       url="https://example.invalid/map.osm.pbf",
                                       bounds=Bounds(-1, -1, 1, 1)),
        )
        if "hillshadeGrids" in self.sample:
            job.request["target"]["terrainProfileVersion"] = 2
        elif "terrainGrids" in self.sample:
            job.request["target"]["terrainProfileVersion"] = 1
        job.map_id = "test-map"
        manifest = build_manifest(
            job, device, PipelineMetadata(), topography=receipt,
            allow_building_pages=getattr(self, "building_pages", False),
        )
        archive = write_pack_archive(device, manifest, self.root / "topography.zip")
        stream = write_map_stream_artifact(
            device, {**manifest, "producer": {"buildSha256": "a" * 64,
                                              "imageDigest": "sha256:" + "b" * 64}},
            P256MapArtifactSigner("topography-test", ec.derive_private_key(4, ec.SECP256R1())),
            self.root / "topography.bmap",
        )
        archive_sha256 = hashlib.sha256(archive.read_bytes()).hexdigest()
        validation = validate_final_assembly_artifact(archive, [ArtifactRecord(
            format=ZIP_STORED_FORMAT, media_type=ZIP_MEDIA_TYPE, filename=archive.name,
            object_key=zip_object_key("test-map", archive_sha256),
            bytes=archive.stat().st_size, sha256=archive_sha256,
        )])
        self.assertEqual(manifest["target"]["topographyProfileVersion"], 1)
        self.assertEqual(manifest["topography"]["recordCount"], receipt["recordCount"])
        self.assertTrue(archive.is_file())
        self.assertGreater(stream.bytes, 0)
        self.assertTrue(validation["zipReceiptValidated"])
        with zipfile.ZipFile(archive) as original:
            entries = {name: original.read(name) for name in original.namelist()}
        entries["LICENSES/Elevation-Sources.txt"] = b"Different source notice\n"
        tampered = self.root / "tampered.zip"
        with zipfile.ZipFile(tampered, "w", compression=zipfile.ZIP_STORED) as changed:
            for name, body in entries.items():
                changed.writestr(name, body)
        tampered_sha256 = hashlib.sha256(tampered.read_bytes()).hexdigest()
        with self.assertRaisesRegex(BuildingScopeError, "elevation source notice differs"):
            validate_final_assembly_artifact(tampered, [ArtifactRecord(
                format=ZIP_STORED_FORMAT, media_type=ZIP_MEDIA_TYPE, filename=tampered.name,
                object_key=zip_object_key("test-map", tampered_sha256),
                bytes=tampered.stat().st_size, sha256=tampered_sha256,
            )])

        pipeline = MapBuildPipeline(
            PipelinePaths(Path(__file__).resolve().parents[3], self.root / "work", self.root / "packs"),
            artifact_store=FileSystemArtifactStore(self.root / "artifacts"),
            map_signer=P256MapArtifactSigner("topography-test", ec.derive_private_key(4, ec.SECP256R1())),
            producer_build_sha256="a" * 64, producer_image_digest="sha256:" + "b" * 64,
            topography_builder=lambda *_args, **_kwargs: (receipt, output / receipt["companion"]["filename"]),
        )
        input_body = {
            "schemaVersion": 1, "sourcePolicySha256": receipt["sourcePolicySha256"],
            "processingGrid": {"policy": "test"}, "gridSize": [2, 2],
            "qualityMode": receipt["qualityMode"], "inputs": receipt["inputs"],
            "algorithm": "test", "runtime": {"rasterio": "test"},
            "topographyProfileVersion": 1,
        }
        for algorithm in ("terrainAlgorithm", "hillshadeAlgorithm"):
            if algorithm in self.sample:
                input_body[algorithm] = self.sample[algorithm]
        job._topography_reuse_identity = {
            **input_body,
            "identitySha256": hashlib.sha256(topography_canonical_bytes(input_body)).hexdigest(),
        }
        job.build_cache_key = "c" * 64
        job.build_compatibility_key = "d" * 64
        packaged = pipeline._package_map(job, device, self.root / "pipeline.zip", validate_final_artifact=True)
        self.assertEqual({artifact.format for artifact in packaged.artifacts},
                         {"zip-stored-v1", "bike-map-stream-v1", "topography-ios-v1"})
        self.packaged_job, self.packaged = deepcopy(job), packaged
        self.assertTrue(packaged.artifact_metrics["finalArtifactValidation"]["zipReceiptValidated"])
        candidate = deepcopy(job)
        candidate.status = JobStatus.READY
        candidate.pack_path = str(packaged.legacy_archive_path)
        candidate.artifacts = packaged.artifacts
        requesting = deepcopy(job)
        with patch("map_platform.pipeline.stable_map_id", return_value="test-map"):
            self.assertTrue(pipeline.validate_exact_reuse_candidate(requesting, candidate))
            # A retained immutable artifact remains reusable after local ZIP cleanup.
            packaged.legacy_archive_path.unlink()
            self.assertTrue(pipeline.validate_exact_reuse_candidate(requesting, candidate))
            requesting._topography_reuse_identity["qualityMode"] = "coarse-50m-v1"
            self.assertFalse(pipeline.validate_exact_reuse_candidate(requesting, candidate))

    def companion(self, path):
        compiled = compile_contours(self.sample, self.selection)
        metadata = write_companion(path, compiled, map_id="test-map", source_policy_sha256="a" * 64,
                                  attribution_sha256="b" * 64, bounds_e7=self.sample["boundsE7"])
        return compiled, metadata

    def test_companion_is_deterministic_and_bound_to_exact_intermediate(self):
        first, second = self.root / "first.btopo", self.root / "second.btopo"
        compiled, metadata = self.companion(first)
        self.companion(second)
        self.assertEqual(hashlib.sha256(first.read_bytes()).digest(), hashlib.sha256(second.read_bytes()).digest())
        self.assertGreater(metadata["tileCount"], 0)
        self.assertEqual(validate_companion(first, expected_map_id="test-map", expected_intermediate=compiled.intermediate_sha256), metadata)
        with self.assertRaises(ValueError):
            validate_companion(first, expected_map_id="another-map")
        with self.assertRaises(ValueError):
            validate_companion(first, expected_intermediate="f" * 64)
        with self.assertRaises(FileExistsError):
            self.companion(first)

    def test_companion_admission_identifies_the_exceeded_budget(self):
        compiled = compile_contours(self.sample, self.selection)
        for limit, message in (
            ("MAX_TILES", "tile admission budget"),
            ("MAX_REFERENCES", "reference admission budget"),
        ):
            with self.subTest(limit=limit), patch(
                f"map_platform.topography_companion.{limit}", 0
            ):
                with self.assertRaisesRegex(
                    TopographyCompanionAdmissionError, message
                ) as raised:
                    write_companion(
                        self.root / f"{limit}.btopo",
                        compiled,
                        map_id="test-map",
                        source_policy_sha256="a" * 64,
                        attribution_sha256="b" * 64,
                        bounds_e7=self.sample["boundsE7"],
                    )
                self.assertEqual(
                    raised.exception.code, "topography_companion_admission"
                )

    def test_companion_rejects_corruption_and_unexpected_schema(self):
        original = self.root / "original.btopo"
        self.companion(original)
        for sql in ("UPDATE tiles SET sha256 = 'bad'", "DELETE FROM tiles WHERE scale = 2",
                    "CREATE VIEW untrusted AS SELECT * FROM tiles", "UPDATE metadata SET json = '{}'",
                    "PRAGMA user_version=2", "UPDATE tiles SET png = X'89504e47'"):
            path = self.root / "mutated.btopo"
            path.write_bytes(original.read_bytes())
            with sqlite3.connect(path) as database:
                database.execute(sql)
            with self.subTest(sql=sql), self.assertRaises(ValueError):
                validate_companion(path)

    @unittest.skipUnless(sys.platform == "darwin" and shutil.which("swiftc"), "Apple Swift/ImageIO compiler required")
    def test_iphone_companion_reader_accepts_python_artifact_and_rejects_mutations(self):
        root = Path(__file__).resolve().parents[3]
        executable = self.root / "companion-validator"
        subprocess.run([sys.executable, str(root / "tools/development/swift_compile.py"),
                        "topography-native-reader", "--", "-parse-as-library",
                        "-o", str(executable)], check=True)
        original = self.root / "original.btopo"
        compiled, metadata = self.companion(original)
        receipt = {"mapEntryID": "entry-123", "mapContentReceipt": "c" * 64, "mapID": "test-map",
                   "sha256": hashlib.sha256(original.read_bytes()).hexdigest(), "bytes": original.stat().st_size,
                   "intermediateSha256": compiled.intermediate_sha256, "sourcePolicySha256": "a" * 64,
                   "attributionSha256": "b" * 64}
        receipt_path = self.root / "receipt.json"
        receipt_path.write_text(json.dumps(receipt))
        def read(path):
            return subprocess.run([str(executable), str(path), str(receipt_path)], check=True, text=True, capture_output=True).stdout.strip()
        self.assertEqual(read(original), f"ok {metadata['tileCount']}")
        receipt["intermediateSha256"] = "f" * 64
        receipt_path.write_text(json.dumps(receipt))
        self.assertEqual(read(original), "invalid")
        receipt["intermediateSha256"] = compiled.intermediate_sha256
        for sql in ("UPDATE tiles SET sha256 = 'bad'", "DELETE FROM tiles WHERE scale = 2",
                    "CREATE VIEW untrusted AS SELECT * FROM tiles", "UPDATE metadata SET json = '{}'",
                    "PRAGMA user_version=2"):
            path = self.root / "mutation.btopo"
            path.write_bytes(original.read_bytes())
            with sqlite3.connect(path) as database:
                database.execute(sql)
            # Rehash the outer receipt to test inner semantic validation too.
            receipt["sha256"] = hashlib.sha256(path.read_bytes()).hexdigest()
            receipt["bytes"] = path.stat().st_size
            receipt_path.write_text(json.dumps(receipt))
            with self.subTest(sql=sql):
                self.assertEqual(read(path), "invalid")

        from map_platform.terrain import encode_grid
        terrain = self.root / "terrain.btopo"
        metadata = write_companion(terrain, compiled, map_id="test-map",
                                   source_policy_sha256="a" * 64, attribution_sha256="b" * 64,
                                   bounds_e7=self.sample["boundsE7"],
                                   terrain_grids={(0, 0): encode_grid(0, 0, [(100, 180, 0)] * 1089)})
        receipt["sha256"] = hashlib.sha256(terrain.read_bytes()).hexdigest()
        receipt["bytes"] = terrain.stat().st_size
        receipt_path.write_text(json.dumps(receipt))
        self.assertEqual(read(terrain), f"ok {metadata['tileCount']}")
        # Exercise the real Swift SQLite query with >512 anchors in one viewport.
        from map_platform.topography_artifacts import Contour, ContourSection
        from dataclasses import replace
        dense = self.root / "dense-labels.btopo"
        section = ContourSection(20, 100, tuple(Contour(800, 1, ((0, 64*y), (4096, 64*y))) for y in range(1, 63)))
        dense_compiled = replace(compiled, sections={(0, 0): section})
        dense_metadata = write_companion(dense, dense_compiled, map_id="test-map",
            source_policy_sha256="a" * 64, attribution_sha256="b" * 64,
            bounds_e7=self.sample["boundsE7"],
            terrain_grids={(0, 0): encode_grid(0, 0, [(100, 180, 0)] * 1089)})
        receipt["sha256"] = hashlib.sha256(dense.read_bytes()).hexdigest()
        receipt["bytes"] = dense.stat().st_size
        receipt_path.write_text(json.dumps(receipt))
        self.assertEqual(subprocess.run([str(executable), str(dense), str(receipt_path), "labels"],
            check=True, text=True, capture_output=True).stdout.strip(), f"ok {dense_metadata['tileCount']}")
        with sqlite3.connect(terrain) as database:
            database.execute("UPDATE terrain SET grid = zeroblob(4372)")
        receipt["sha256"] = hashlib.sha256(terrain.read_bytes()).hexdigest()
        receipt["bytes"] = terrain.stat().st_size
        receipt_path.write_text(json.dumps(receipt))
        self.assertEqual(read(terrain), "invalid")

    def test_empty_companion_is_valid_and_cancelled_write_is_not_published(self):
        self.sample["contours"] = []
        path = self.root / "empty.btopo"
        compiled, metadata = self.companion(path)
        self.assertEqual(metadata["tileCount"], 0)
        def cancelled():
            raise InterruptedError("cancelled")
        cancelled_path = self.root / "cancelled.btopo"
        with self.assertRaises((InterruptedError, sqlite3.OperationalError)):
            write_companion(cancelled_path, compiled, map_id="test-map", source_policy_sha256="a" * 64,
                            attribution_sha256="b" * 64, bounds_e7=self.sample["boundsE7"], cancel=cancelled)
        self.assertFalse(cancelled_path.exists())
