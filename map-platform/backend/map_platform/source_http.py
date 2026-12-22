"""Provider-scoped transport: validate the initial URL and every redirect."""
from __future__ import annotations

import re
import urllib.parse
import urllib.request

GEOFABRIK_HOSTS = frozenset({"download.geofabrik.de", "download.openstreetmap.fr"})

GWDG_EXTRACT_ROOT = "https://ftp.gwdg.de/pub/misc/openstreetmap/download.geofabrik.de/"


def _is_extract_redirect(source: str, target: str) -> bool:
    # Only the matching current PBF can leave Geofabrik for this terminal mirror.
    match = re.fullmatch(
        r"https://download\.geofabrik\.de/(?:[A-Za-z0-9_-]+/)*([A-Za-z0-9_-]+-latest\.osm\.pbf)",
        source,
    )
    return match is not None and target == GWDG_EXTRACT_ROOT + match[1]


def validate_geofabrik_url(value: str) -> str:
    try:
        url = urllib.parse.urlsplit(value)
        valid = (
            isinstance(value, str) and len(value) <= 2048 and url.scheme == "https"
            and url.hostname in GEOFABRIK_HOSTS and url.port in (None, 443)
            and not url.username and not url.password and not url.fragment
            and not url.query and not any(ord(char) <= 32 for char in value)
            and not any(part in (".", "..") for part in urllib.parse.unquote(url.path).split("/"))
        )
    except (ValueError, TypeError):
        valid = False
    if not valid:
        raise ValueError("source URL is outside the approved HTTPS provider")
    return value


class ProviderRedirectHandler(urllib.request.HTTPRedirectHandler):
    max_redirections = 3

    def redirect_request(self, request, response, code, message, headers, newurl):
        source = validate_geofabrik_url(request.full_url)
        mirror = _is_extract_redirect(source, newurl)
        if not mirror or request.get_method() not in ("GET", "HEAD"):
            validate_geofabrik_url(newurl)
        redirected = super().redirect_request(request, response, code, message, headers, newurl)
        if redirected is not None and mirror:
            # Only carry cache validators and range headers across this origin change.
            for name in list(redirected.headers):
                if name.lower() not in {"range", "if-range", "if-none-match", "if-modified-since"}:
                    redirected.remove_header(name)
        if redirected is not None and request.get_method() == "HEAD":
            redirected.method = "HEAD"
        return redirected


def open_geofabrik_url(request, *, timeout):
    validate_geofabrik_url(request.full_url if isinstance(request, urllib.request.Request) else request)
    return urllib.request.build_opener(ProviderRedirectHandler()).open(request, timeout=timeout)
