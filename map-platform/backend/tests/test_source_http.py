import io
import tempfile
import unittest
from email.message import Message
from pathlib import Path
from unittest.mock import patch
from urllib.request import Request
from urllib.response import addinfourl

from map_platform.models import Bounds, SourceRegion
from map_platform.source_cache import SourceCache
from map_platform.source_http import ProviderRedirectHandler, open_geofabrik_url


SOURCE = "https://download.geofabrik.de/europe/germany-latest.osm.pbf"
CANONICAL = SOURCE.replace("/europe/", "/europe/germany/")
MIRROR = "https://ftp.gwdg.de/pub/misc/openstreetmap/download.geofabrik.de/germany-latest.osm.pbf"


def redirect(request, url):
    return ProviderRedirectHandler().redirect_request(request, None, 307, "", {}, url)


class GeofabrikMirrorTests(unittest.TestCase):
    def test_head_follows_provider_to_matching_extract_only(self):
        headers = {"If-None-Match": '"v1"', "Authorization": "test", "Cookie": "test"}
        request = redirect(Request(SOURCE, method="HEAD", headers=headers), CANONICAL)
        response = redirect(request, MIRROR)
        self.assertEqual(response.get_method(), "HEAD")
        self.assertEqual(response.full_url, MIRROR)
        self.assertEqual(response.headers, {"If-none-match": '"v1"'})
        with self.assertRaises(ValueError):
            redirect(response, SOURCE)

    def test_mirror_is_not_an_initial_download_origin(self):
        with patch("urllib.request.build_opener") as build, self.assertRaises(ValueError):
            open_geofabrik_url(MIRROR, timeout=1)
        build.assert_not_called()

    def test_wrong_origin_path_resource_and_authority_are_rejected(self):
        for target in (
            MIRROR.replace("https:", "http:"),
            MIRROR.replace("ftp.gwdg.de", "ftp.gwdg.de.example.org"),
            MIRROR.replace("ftp.gwdg.de", "ftp.gwdg.de:8443"),
            MIRROR.replace("ftp.gwdg.de", "user@ftp.gwdg.de"),
            MIRROR.replace("/pub/", "/other/"),
            MIRROR.replace("/pub/", "/pub/%2e%2e/"),
            MIRROR.replace("germany-", "europe-"),
            MIRROR + "?x=1", MIRROR + "#section", MIRROR + ".md5",
        ):
            with self.subTest(target=target), self.assertRaises(ValueError):
                redirect(Request(SOURCE), target)
        for source in (
            SOURCE.replace("download.geofabrik.de", "download.openstreetmap.fr"),
            "https://download.geofabrik.de/index-v1.json",
            SOURCE.replace("latest", "261219"),
        ):
            with self.subTest(source=source), self.assertRaises(ValueError):
                redirect(Request(source), MIRROR)

    def test_interrupted_mirror_download_reenters_through_provider(self):
        region = SourceRegion("de", "geofabrik", "Germany", SOURCE,
                              Bounds(5, 47, 15, 55), "backend/data/source-pbf/de.osm.pbf")
        requests = []

        def fetch(_handler, request):
            requests.append(request)
            if request.full_url == SOURCE:
                headers = Message()
                headers["Location"] = MIRROR
                response = addinfourl(io.BytesIO(), headers, SOURCE, 307)
                response.msg = "Temporary Redirect"
                return response
            self.assertEqual(request.full_url, MIRROR)
            partial = request.has_header("Range")
            headers = {"ETag": '"v1"', "Content-Length": "4" if partial else "8"}
            if partial:
                headers["Content-Range"] = "bytes 4-7/8"
            response = addinfourl(
                io.BytesIO(b"data" if partial else b"map-"), headers, MIRROR, 206 if partial else 200
            )
            response.msg = "OK"
            return response

        with tempfile.TemporaryDirectory() as tmp, patch(
            "urllib.request.HTTPSHandler.https_open", new=fetch
        ):
            root = Path(tmp)
            cached = SourceCache(root / "repo", root / "cache.json", data_root=root / "data").ensure(region)
            self.assertEqual(cached.path.read_bytes(), b"map-data")
            self.assertEqual(cached.source_url, SOURCE)
            self.assertEqual(cached.resolved_url, MIRROR)
            self.assertEqual([r.full_url for r in requests], [SOURCE, MIRROR, SOURCE, MIRROR])
            self.assertEqual(requests[-1].get_header("Range"), "bytes=4-")
            self.assertEqual(requests[-1].get_header("If-range"), '"v1"')
