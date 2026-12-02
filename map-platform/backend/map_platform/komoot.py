"""Explicit distributor publications and per-installation Komoot partner grants."""

import argparse
import base64
from contextlib import contextmanager
import fcntl
import hashlib
import json
import logging
import os
from pathlib import Path
import subprocess
import re
import sqlite3
import tempfile
import time
from urllib.parse import parse_qs, quote, urlencode, urlsplit
from xml.etree import ElementTree

from cryptography.fernet import Fernet, InvalidToken

from .strava_client import StravaClientError, UrllibStravaTransport

MAX_GPX = 4 * 1024 * 1024
AUTH = "https://auth-api.main.komoot.net"
API = "https://external-api.komoot.de/v007"


class KomootError(Exception):
    def __init__(self, status, message):
        self.status = status
        super().__init__(message)


def tour_link(link):
    try:
        if not isinstance(link, str) or len(link) > 4096:
            raise ValueError()
        url = urlsplit(link.strip())
        match = re.fullmatch(
            r"/(?:[a-z]{2}(?:-[a-z]{2})?/)?tour/([1-9][0-9]{0,19})/?", url.path
        )
        if (
            url.scheme != "https"
            or url.netloc.lower() not in {"komoot.com", "www.komoot.com"}
            or not match
        ):
            raise ValueError()
        tokens = parse_qs(url.query, keep_blank_values=True).get("share_token", [])
        if tokens and (
            len(tokens) != 1 or not re.fullmatch(r"[A-Za-z0-9_-]{1,512}", tokens[0])
        ):
            raise ValueError()
        return match[1], tokens[0] if tokens else ""
    except ValueError:
        raise KomootError(
            400, "Paste a full Komoot tour link from Share → Copy link."
        ) from None


def checked_gpx(data):
    if not 0 < len(data) <= MAX_GPX:
        raise KomootError(422, "The GPX file is empty or exceeds 4 MiB.")
    try:
        # Accept UTF-8 GPX; exclude DTDs before parsing operator or upstream XML.
        xml = data.decode("utf-8-sig")
        if "\x00" in xml or "<!DOCTYPE" in xml:
            raise ValueError()
        root = ElementTree.fromstring(xml)
        if root.tag not in {
            "gpx",
            "{http://www.topografix.com/GPX/1/1}gpx",
            "{http://www.topografix.com/GPX/1/0}gpx",
        }:
            raise ValueError()
        if root.find(".//{*}trkpt") is None and root.find(".//{*}rtept") is None:
            raise ValueError()
    except (UnicodeError, ElementTree.ParseError, ValueError):
        raise KomootError(422, "The download did not contain a GPX route.") from None
    return data


class Publications:
    def __init__(self, root):
        self.path = root / "komoot" / "publications.sqlite3"

    @contextmanager
    def database(self):
        self.path.parent.mkdir(parents=True, exist_ok=True)
        db = sqlite3.connect(self.path)
        try:
            with db:
                db.execute(
                    "CREATE TABLE IF NOT EXISTS routes(id TEXT PRIMARY KEY, token_hash TEXT, gpx BLOB)"
                )
                yield db
        finally:
            db.close()

    def publish(self, link, data):
        route, token = tour_link(link)
        with self.database() as db:
            db.execute(
                "INSERT OR REPLACE INTO routes VALUES (?, ?, ?)",
                (route, hashlib.sha256(token.encode()).hexdigest(), checked_gpx(data)),
            )

    def unpublish(self, link):
        route, _ = tour_link(link)
        with self.database() as db:
            db.execute("DELETE FROM routes WHERE id=?", (route,))

    def find(self, route, token):
        if not self.path.exists():
            return None
        with self.database() as db:
            row = db.execute(
                "SELECT gpx FROM routes WHERE id=? AND token_hash IN (?, ?)",
                (
                    route,
                    hashlib.sha256(token.encode()).hexdigest(),
                    hashlib.sha256(b"").hexdigest(),
                ),
            ).fetchone()
        return row[0] if row else None


class KomootPartner:
    def __init__(self, root, transport=None):
        self.root = root / "komoot" / "connections"
        self.client = os.getenv("KOMOOT_CLIENT_ID")
        self.secret = os.getenv("KOMOOT_CLIENT_SECRET")
        key = os.getenv("KOMOOT_TOKEN_KEY")
        if any((self.client, self.secret, key)) and not all(
            (self.client, self.secret, key)
        ):
            raise ValueError(
                "Configure KOMOOT_CLIENT_ID, KOMOOT_CLIENT_SECRET and KOMOOT_TOKEN_KEY together"
            )
        self.cipher = Fernet(key.encode()) if key else None
        self.transport = transport or UrllibStravaTransport()

    @contextmanager
    def locked_path(self, installation):
        if not self.cipher:
            raise KomootError(
                404,
                "This route has not been published to Bicino. Partner import is unavailable.",
            )
        self.root.mkdir(mode=0o700, parents=True, exist_ok=True)
        path = self.root / hashlib.sha256(installation.encode()).hexdigest()
        # Refresh tokens can rotate. Serialize each installation across API processes.
        with path.with_suffix(".lock").open("a") as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                raise KomootError(429, "This Komoot connection is busy. Try again shortly.") from None
            yield path

    @contextmanager
    def record(self, installation):
        with self.locked_path(installation) as path:
            try:
                state = json.loads(self.cipher.decrypt(path.read_bytes()))
                if not isinstance(state, dict):
                    raise ValueError()
            except FileNotFoundError:
                state = {}
            except (InvalidToken, ValueError, UnicodeError):
                logging.getLogger(__name__).warning("Unreadable Komoot connection record")
                state = {}

            def save():
                if not state:
                    path.unlink(missing_ok=True)
                    return
                with tempfile.NamedTemporaryFile(dir=self.root, delete=False) as tmp:
                    tmp.write(self.cipher.encrypt(json.dumps(state).encode()))
                os.replace(tmp.name, path)

            yield state, save

    def send(self, url, *, form=None, token=None):
        headers = {"Accept": "application/gpx+xml" if token else "application/json"}
        if token:
            headers["Authorization"] = "Bearer " + token
        else:
            basic = base64.b64encode(f"{self.client}:{self.secret}".encode()).decode()
            headers.update(
                {
                    "Authorization": "Basic " + basic,
                    "Content-Type": "application/x-www-form-urlencoded",
                }
            )
        limit = MAX_GPX if token else 16384
        try:
            reply = self.transport.request(
                method="GET" if token else "POST",
                url=url,
                headers=headers,
                body=urlencode(form).encode() if form else None,
                timeout_seconds=12,
                maximum_body_bytes=limit,
            )
        except StravaClientError:
            raise KomootError(503, "Komoot is unavailable. Try again later.") from None
        if (
            len(reply.body) > limit
            or 300 <= reply.status_code < 400
            or reply.status_code >= 500
        ):
            raise KomootError(502, "Komoot returned an unexpected response.")
        if reply.status_code == 429:
            raise KomootError(429, "Komoot is busy. Try again later.")
        return reply

    def start(self, installation):
        with self.record(installation) as (state, save):
            reply = self.send(
                f"{AUTH}/v1/clients/{quote(self.client, safe='')}/device_code/",
                form={"scope": "profile"},
            )
            data = self.document(reply)
            if not all(
                isinstance(data.get(k), str) and data[k]
                for k in ("device_code", "user_code")
            ):
                raise KomootError(502, "Invalid Komoot connection response.")
            interval = self.seconds(data, "interval")
            expiry = self.seconds(data, "expires_in")
            state["pending"] = dict(
                code=data["device_code"],
                expires=time.time() + expiry,
                next=time.time() + interval,
                interval=interval,
            )
            save()
            return {
                "userCode": data["user_code"],
                "interval": interval,
                "expiresIn": expiry,
            }

    @staticmethod
    def document(reply):
        try:
            data = json.loads(reply.body)
            if reply.status_code != 200 or not isinstance(data, dict):
                raise ValueError()
            return data
        except (ValueError, UnicodeError):
            raise KomootError(502, "Komoot could not complete authorization.") from None

    @staticmethod
    def seconds(data, field):
        n = data.get(field)
        if type(n) is not int or n <= 0:
            raise KomootError(502, "Invalid Komoot expiration or polling interval.")
        return n

    def grant(self, reply, previous=None):
        data = self.document(reply)
        access = data.get("access_token")
        refresh = data.get("refresh_token") or previous
        if not all(isinstance(x, str) and x for x in (access, refresh)):
            raise KomootError(502, "Komoot returned an incomplete grant.")
        return dict(
            access=access,
            refresh=refresh,
            expires=time.time() + self.seconds(data, "expires_in"),
        )

    def poll(self, installation):
        with self.record(installation) as (state, save):
            pending = state.get("pending")
            now = time.time()
            if not pending or now >= pending["expires"]:
                raise KomootError(410, "The connection code expired. Connect again.")
            if now < pending["next"]:
                return False
            pending["next"] = now + pending["interval"]
            save()
            reply = self.send(
                AUTH + "/oauth/token",
                form={"grant_type": "device_code", "device_code": pending["code"]},
            )
            if reply.status_code == 204:
                return False
            if reply.status_code == 400:
                error = self.oauth_error(reply.body)
                if error == "authorization_pending":
                    return False
                if error == "slow_down":
                    pending["interval"] += 5
                    pending["next"] = time.time() + pending["interval"]
                    save()
                    return False
                if error in ("access_denied", "expired_token"):
                    del state["pending"]
                    save()
                    if error == "expired_token":
                        raise KomootError(410, "The connection code expired. Connect again.")
                    raise KomootError(403, "Komoot did not approve this connection.")
            state["grant"] = self.grant(reply)
            del state["pending"]
            save()
            return True

    def disconnect(self, installation):
        with self.locked_path(installation) as path:
            path.unlink(missing_ok=True)

    def download(self, installation, route, token):
        url = f"{API}/tours/{route}.gpx"
        if token:
            url += "?" + urlencode({"share_token": token})
        access = self.access_token(installation)
        reply = self.send(url, token=access)
        if reply.status_code == 401:
            access = self.access_token(installation, rejected=access)
            reply = self.send(url, token=access)
        return self.route_data(reply)

    def access_token(self, installation, rejected=None):
        with self.record(installation) as (state, save):
            grant = state.get("grant")
            if not grant:
                raise KomootError(
                    409, "Connect your Komoot account to import this route."
                )
            # Another request may already have rotated the rejected token.
            if grant["access"] != rejected and time.time() + 5 < grant["expires"]:
                return grant["access"]
            reply = self.send(
                AUTH + "/oauth/token",
                form={"grant_type": "refresh_token", "refresh_token": grant["refresh"]},
            )
            if reply.status_code == 400 and self.oauth_error(reply.body) == "invalid_grant":
                del state["grant"]
                save()
                raise KomootError(409, "Reconnect your Komoot account.")
            state["grant"] = self.grant(reply, grant["refresh"])
            save()
            return state["grant"]["access"]

    @staticmethod
    def oauth_error(body):
        try:
            data = json.loads(body)
            return data.get("error") if isinstance(data, dict) else None
        except (ValueError, UnicodeError):
            return None

    @staticmethod
    def route_data(reply):
        if reply.status_code in {403, 404}:
            raise KomootError(
                reply.status_code, "Komoot did not grant export access to this tour."
            )
        if reply.status_code != 200:
            raise KomootError(502, "Komoot could not export the route.")
        return checked_gpx(reply.body)


def chrome_export(link, downloads, timeout=300):
    """Leave sign-in and entitlement checks to Chrome's regular Komoot UI."""
    route, token = tour_link(link)
    url = f"https://www.komoot.com/tour/{route}"
    if token:
        url += "?" + urlencode({"share_token": token})
    pattern = re.compile(rf"(?<![0-9]){route}(?![0-9])")

    def candidates():
        return {
            path: path.stat().st_mtime_ns
            for path in downloads.glob("*.gpx")
            if pattern.search(path.name)
        }

    before = candidates()
    subprocess.run(["open", "-a", "Google Chrome", url], check=True)
    print(
        "In Chrome, choose Download GPX. Waiting for the export in",
        downloads,
        flush=True,
    )
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        changed = [p for p, stamp in candidates().items() if before.get(p) != stamp]
        if len(changed) > 1:
            raise KomootError(409, "Several exports matched. Choose one using --gpx.")
        if changed:
            return changed[0]
        time.sleep(0.5)
    raise KomootError(
        408, "No matching GPX download appeared. Choose the export using --gpx."
    )


def main():
    parser = argparse.ArgumentParser(
        description="Manage explicitly distributed Komoot GPX exports."
    )
    parser.add_argument("--data-root", required=True, type=Path)
    parser.add_argument("action", choices=("publish", "unpublish"))
    source = parser.add_mutually_exclusive_group()
    source.add_argument("--gpx", type=Path)
    source.add_argument(
        "--chrome",
        action="store_true",
        help="Export using the signed-in Chrome profile on macOS",
    )
    parser.add_argument("--downloads", type=Path, default=Path.home() / "Downloads")
    parser.add_argument(
        "--public",
        action="store_true",
        help="Explicitly publish a bare tour ID without a share token",
    )
    args = parser.parse_args()
    from getpass import getpass

    link = getpass("Komoot share link: ")
    catalog = Publications(args.data_root)
    if args.action == "unpublish":
        catalog.unpublish(link)
    else:
        _, token = tour_link(link)
        if not token and not args.public:
            parser.error(
                "Copy a share link, or pass --public to distribute by bare tour ID."
            )
        if not (args.gpx or args.chrome):
            parser.error("publish requires --gpx or --chrome")
        path = chrome_export(link, args.downloads) if args.chrome else args.gpx
        with path.open("rb") as file:
            catalog.publish(link, file.read(MAX_GPX + 1))


if __name__ == "__main__":
    main()
