from __future__ import annotations

import base64
import hashlib
import hmac
import json
import secrets
import time
import uuid
from sqlalchemy import and_, delete, func, or_, select, update
from sqlalchemy.dialects.postgresql import insert as pg_insert
from sqlalchemy.dialects.sqlite import insert as sqlite_insert

from .database import (Database, accounts, blocks, content, devices, exposures, friendships, friend_shares,
                       insert_ignore, invites, limits, links, media, members, messages, outbox,
                       deletion_receipts, rides)
from .geometry import distance, route_progress, sanitize_track
from .media import sanitize_avatar
from .route_archive import archive_fingerprint, route_fingerprint


class SocialError(Exception):
    def __init__(self, code: str, status: int = 400):
        self.code, self.status = code, status
        super().__init__(code)


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("duplicate_json_key")
        result[key] = value
    return result


def identifier():
    return str(uuid.uuid4())


def digest(value):
    return hashlib.sha256(value.encode()).hexdigest()


def upsert(c, table, values, keys, changes=None):
    statement = (pg_insert if c.dialect.name == "postgresql" else sqlite_insert)(table).values(**values)
    if changes is None:
        statement = statement.on_conflict_do_nothing(index_elements=keys)
    else:
        statement = statement.on_conflict_do_update(index_elements=keys, set_=changes)
    c.execute(statement)


def row(c, table, condition):
    result = c.execute(select(table).where(condition)).mappings().first()
    if result is None:
        raise SocialError("not_found", 404)
    return dict(result)


LIBRARY_SOURCE_PREFIX = "library:"


def shareable_body(body):
    """A content body without the owner's private library card and sync fields."""
    if isinstance(body, dict) and ("website" in body or "library" in body):
        return {k: v for k, v in body.items() if k not in {"website", "library"}}
    return body


def public_content(item):
    """Strip storage-only fields (activity source IDs, geometry digests, card fields)."""
    value = {k: v for k, v in item.items() if k not in {"source", "fingerprint"}}
    if "body" in value:
        value["body"] = shareable_body(value["body"])
    return value


class SocialService:
    MAX_SHARING_SECONDS = 4 * 3600
    # A recipient is alerted for a room at most once per day, however often the
    # organizer re-issues a revoked invitation.
    INVITE_ALERT_INTERVAL = 86400
    def __init__(self, database, media_store, clock=time.time):
        self.db, self.media, self.now = database, media_store, clock

    def expose(self, c, viewer, fingerprint, owner):
        """Record that Bicino gave this viewer another rider's route geometry."""
        if viewer and fingerprint and viewer != owner:
            insert_ignore(c, exposures, [{"viewer": viewer, "fingerprint": fingerprint,
                                          "owner": owner, "created": self.now()}],
                          ["viewer", "fingerprint", "owner"])

    def expose_content(self, c, viewer, item):
        if item["kind"] == "route":
            self.expose(c, viewer, item.get("fingerprint"), item["owner"])

    def account(self, principal):
        def perform(c):
            condition = and_(accounts.c.project == principal.project, accounts.c.uid == principal.uid)
            account = c.execute(select(accounts).where(condition)).mappings().first()
            if account is None:
                if c.scalar(select(accounts.c.id).where(and_(accounts.c.project == principal.project,
                        accounts.c.uid == "deleted:"+digest(principal.uid)))):
                    raise SocialError("account_deleted", 403)
                upsert(c, accounts, {"id": identifier(), "project": principal.project,
                       "uid": principal.uid, "name": "Rider", "state": "active", "version": 1,
                       "privacy": {"zones": [], "requests": True, "invitations": True, "notifications": True},
                       "created": self.now()}, ["project", "uid"])
                account = row(c, accounts, condition)
            if account["state"] == "deleting":
                raise SocialError("account_deleting", 403)
            if account["state"] != "active":
                raise SocialError("account_unavailable", 403)
            return account["id"]
        return self.db.run(perform)

    def active(self, c, account):
        result = row(c, accounts, accounts.c.id == account)
        if result["state"] != "active":
            raise SocialError("account_unavailable", 403)
        return result

    def rate(self, account, category, maximum, seconds=3600):
        def perform(c):
            self.db.lock(c, account)
            self.active(c, account)
            key, window = f"{account}:{category}", int(self.now()//seconds)
            upsert(c, limits, {"key": key, "window": window, "count": 1, "expires": (window+2)*seconds}, ["key", "window"],
                   {"count": limits.c.count+1})
            return c.scalar(select(limits.c.count).where(and_(limits.c.key == key, limits.c.window == window)))
        if self.db.run(perform) > maximum:
            raise SocialError("rate_limited", 429)

    def anonymous_rate(self, category, bucket, maximum, seconds=3600):
        """Durable fixed-window limit keyed by something other than an account.

        `bucket` is a client-network or verified-subject digest, never raw input.
        Counters live in the shared limits table, so every API replica enforces
        the same bound, and expire with their window.
        """
        def perform(c):
            key, window = f"anon:{category}:{bucket}", int(self.now()//seconds)
            upsert(c, limits, {"key": key, "window": window, "count": 1, "expires": (window+2)*seconds}, ["key", "window"],
                   {"count": limits.c.count+1})
            return c.scalar(select(limits.c.count).where(and_(limits.c.key == key, limits.c.window == window)))
        if self.db.run(perform) > maximum:
            raise SocialError("rate_limited", 429)

    def blocked(self, c, a, b):
        return c.scalar(select(blocks.c.owner).where(or_(
            and_(blocks.c.owner == a, blocks.c.target == b),
            and_(blocks.c.owner == b, blocks.c.target == a)))) is not None

    def pair_allowed(self, c, a, b):
        self.active(c, a)
        self.active(c, b)
        if self.blocked(c, a, b):
            raise SocialError("not_found", 404)

    def friends(self, c, a, b):
        a, b = sorted((a, b))
        return c.scalar(select(friendships.c.id).where(and_(friendships.c.a == a,
            friendships.c.b == b, friendships.c.status == "accepted"))) is not None

    def profile(self, c, viewer, target, own=False):
        self.pair_allowed(c, viewer, target)
        account = self.active(c, target)
        result = {"id": target, "username": account["username"], "displayName": account["name"],
                  "avatarID": account["avatar"], "version": account["version"]}
        if own:
            from .models import Privacy
            result["privacy"] = Privacy.model_validate(account["privacy"]).model_dump()
        return result

    def edit_profile(self, c, actor, data):
        self.db.lock(c, actor)
        account = self.active(c, actor)
        if data.version != account["version"]:
            raise SocialError("version_conflict", 409)
        if c.scalar(select(accounts.c.id).where(and_(accounts.c.username == data.username,
                                                     accounts.c.id != actor))):
            raise SocialError("username_unavailable", 409)
        privacy = data.privacy.model_dump()
        if account["privacy"].get("zones", []) != privacy["zones"]:
            # No raw activity coordinates are retained. Require owner resubmission.
            c.execute(update(content).where(and_(content.c.owner == actor, content.c.kind == "activity"))
                      .values(visibility="private", body={"needsReprocessing": True}, revision=content.c.revision+1))
            c.execute(delete(links).where(links.c.owner == actor))
        c.execute(update(accounts).where(accounts.c.id == actor).values(
            username=data.username, name=data.displayName.strip(), privacy=privacy, version=account["version"]+1))
        return self.profile(c, actor, actor, True)

    def emit(self, c, owner, kind, body):
        c.execute(outbox.insert().values(id=identifier(), owner=owner, kind=kind, body=body,
                                        created=self.now(), attempts=0, next_attempt=0))

    def friend_request(self, c, actor, target):
        if actor == target:
            raise SocialError("self_request")
        self.db.lock(c, actor, target)
        self.pair_allowed(c, actor, target)
        if not self.active(c, target)["privacy"].get("requests", True):
            raise SocialError("requests_disabled", 403)
        a, b = sorted((actor, target))
        existing = c.execute(select(friendships).where(and_(friendships.c.a == a, friendships.c.b == b))).mappings().first()
        if existing and (existing["status"] == "accepted" or (existing["status"] == "pending" and self.now()-existing["updated"] <= 30*86400)):
            return dict(existing)
        if existing and existing["status"] == "declined" and existing["sender"] == actor:
            raise SocialError("request_declined", 409)
        recipient_reopening = existing and existing["status"] == "declined" and existing["sender"] != actor
        if existing and not recipient_reopening and self.now()-existing["updated"] < 86400:
            raise SocialError("request_cooldown", 429)
        values = {"id": existing["id"] if existing else identifier(), "a": a, "b": b,
                  "sender": actor, "status": "pending", "updated": self.now()}
        upsert(c, friendships, values, ["a", "b"], values)
        self.emit(c, target, "friend_request", {"requestID": values["id"]})
        return values

    def friend_action(self, c, actor, request_id, action):
        item = row(c, friendships, friendships.c.id == request_id)
        self.db.lock(c, item["a"], item["b"])
        item = row(c, friendships, friendships.c.id == request_id)
        if actor not in {item["a"], item["b"]}:
            raise SocialError("not_found", 404)
        self.pair_allowed(c, item["a"], item["b"])
        if item["sender"] == actor or item["status"] != "pending":
            raise SocialError("invalid_transition", 409)
        if self.now()-item["updated"] > 30*86400:
            raise SocialError("expired", 410)
        c.execute(update(friendships).where(friendships.c.id == request_id)
                  .values(status=action, updated=self.now()))
        return {"status": action}

    def remove_friend(self, c, actor, target, block=False):
        self.db.lock(c, actor, target)
        self.active(c, actor)
        self.active(c, target)
        a, b = sorted((actor, target))
        c.execute(delete(friend_shares).where(or_(
            and_(friend_shares.c.owner == actor, friend_shares.c.recipient == target),
            and_(friend_shares.c.owner == target, friend_shares.c.recipient == actor))))
        # Neither removing nor blocking can erase the recipient's refusal.
        c.execute(update(friendships).where(and_(friendships.c.a == a, friendships.c.b == b,
                                                 friendships.c.status != "declined"))
                  .values(status="removed", updated=self.now()))
        c.execute(update(invites).where(and_(or_(
            and_(invites.c.sender == actor, invites.c.recipient == target),
            and_(invites.c.sender == target, invites.c.recipient == actor)), invites.c.status == "pending"))
                  .values(status="revoked"))
        if block:
            upsert(c, blocks, {"owner": actor, "target": target}, ["owner", "target"])
            shared = list(c.scalars(select(members.c.ride).where(and_(members.c.account == actor,
                                                               members.c.status == "accepted"))))
            for ride_id in shared:
                target_member = c.execute(select(members).where(and_(members.c.ride == ride_id,
                    members.c.account == target, members.c.status == "accepted"))).first()
                if target_member:
                    ride = row(c, rides, rides.c.id == ride_id)
                    removed = target if ride["owner"] == actor else actor
                    c.execute(update(members).where(and_(members.c.ride == ride_id, members.c.account == removed))
                              .values(status="removed", sharing=False, stats=False, live=None))
        return {"status": "blocked" if block else "removed"}

    def prepare_avatar(self, actor, raw):
        variants = sanitize_avatar(raw)
        asset, receipts = identifier(), {}
        for name, value in variants.items():
            key = f"avatars/{actor}/{asset}/{name}.png"
            self.media.put(key, value)
            receipts[name] = {"key": key, "sha256": hashlib.sha256(value).hexdigest()}
        return asset, receipts

    def set_avatar(self, c, actor, prepared, version):
        self.db.lock(c, actor)
        account = self.active(c, actor)
        if version != account["version"]:
            raise SocialError("version_conflict", 409)
        asset, receipts = prepared
        c.execute(media.insert().values(id=asset, owner=actor, variants=receipts, created=self.now()))
        if account["avatar"]:
            self.emit(c, actor, "delete_media", {"assetID": account["avatar"]})
        c.execute(update(accounts).where(accounts.c.id == actor).values(avatar=asset, version=version+1))
        return self.profile(c, actor, actor, True)

    def remove_avatar(self, c, actor):
        self.db.lock(c, actor)
        account = self.active(c, actor)
        if account["avatar"]:
            self.emit(c, actor, "delete_media", {"assetID": account["avatar"]})
        c.execute(update(accounts).where(accounts.c.id == actor).values(avatar=None, version=accounts.c.version+1))
        return self.profile(c, actor, actor, True)

    def content_read(self, c, actor, content_id, *, capability=False):
        item = row(c, content, content.c.id == content_id)
        self.active(c, item["owner"])
        if actor:
            self.pair_allowed(c, actor, item["owner"])
        if actor != item["owner"]:
            visible = (item["visibility"] == "friends" and actor and self.friends(c, actor, item["owner"]))
            if not visible and not (capability and item["visibility"] == "link"):
                raise SocialError("not_found", 404)
        return item

    def replay_receipt(self, result):
        if "profileID" in result and "sharing" in result:
            return {"receipt": "friend_consent", "id": result["profileID"]}
        # Store references, never route bodies, capability secrets or profiles.
        if "members" in result and "riders" in result:
            return {"receipt": "ride", "id": result["id"], "minted": "joinCode" in result}
        if "kind" in result and "body" in result:
            return {"receipt": "content", "id": result["id"]}
        if "displayName" in result:
            return {"receipt": "profile", "id": result["id"]}
        if "a" in result and "b" in result:
            return {"receipt": "friendship", "id": result["id"]}
        if "url" in result:
            return {"receipt": "link", "id": result["id"]}
        if "joinCode" in result:
            return {"receipt": "mint"}
        return result

    def replay(self, c, actor, result):
        kind = result.get("receipt")
        if kind == "friend_consent":
            return self.friend_consent_read(c, actor, result["id"])
        if kind == "ride":
            value = self.ride_read(c, actor, result["id"])
            if result.get("minted"):
                value["invitationCodeNeedsRotation"] = True
            return value
        if kind == "content":
            return public_content(self.content_read(c, actor, result["id"]))
        if kind == "profile":
            return self.profile(c, actor, result["id"], result["id"] == actor)
        if kind == "friendship":
            item = row(c, friendships, friendships.c.id == result["id"])
            self.pair_allowed(c, item["a"], item["b"])
            return row(c, friendships, friendships.c.id == result["id"])
        if kind == "link":
            link = row(c, links, and_(links.c.id == result["id"], links.c.owner == actor, links.c.expires > self.now()))
            self.content_read(c, actor, link["content"])
            raise SocialError("fresh_link_required", 409)
        if kind == "mint":
            raise SocialError("fresh_invitation_required", 409)
        return result

    @staticmethod
    def parse_route_upload(archive_text, payload_text, library=False):
        """Decode and fully validate an uploaded route archive and its exact hash payload."""
        try:
            archive = json.loads(archive_text, object_pairs_hook=unique_object, parse_constant=lambda _: (_ for _ in ()).throw(ValueError()))
            payload = json.loads(payload_text, object_pairs_hook=unique_object, parse_constant=lambda _: (_ for _ in ()).throw(ValueError()))
            if (payload != {k: v for k, v in archive.items() if k != "contentHash"}
                    or digest(payload_text) != archive.get("contentHash")):
                raise ValueError()
            from .route_archive import validate_archive
            validate_archive(archive, library=library)
            route = archive["route"]
            points = route["points"]
            from .models import Point
            if (archive["schemaVersion"] != 1 or len(points) < 2 or len(points) > 20000
                    or not isinstance(archive["contentHash"], str) or len(archive["contentHash"]) != 64):
                raise ValueError()
            if not library and (route.get("sourceReference") or archive.get("deleteAfter") is not None):
                raise ValueError()
            for point in points:
                Point.model_validate(point)
            uuid.UUID(route["id"])
        except (ValueError, KeyError, TypeError, AttributeError, OverflowError, RecursionError):
            raise SocialError("route_not_redistributable") from None
        return archive, route

    def upload_route(self, c, actor, data, website=None):
        self.db.lock(c, actor)
        self.active(c, actor)
        archive, route = self.parse_route_upload(data.archive, data.hashPayload)
        points = route["points"]
        fingerprint = route_fingerprint(points)
        if c.scalar(select(exposures.c.owner).where(and_(exposures.c.viewer == actor,
                exposures.c.fingerprint == fingerprint, exposures.c.owner != actor)).limit(1)) is not None:
            # Saved, duplicated, reversed or re-imported copies of a route that
            # Bicino gave this rider remain the owner's to share. The client's
            # sharing-rights confirmation is not authority over someone else's route.
            raise SocialError("route_redistribution_not_permitted", 403)
        if c.scalar(select(func.count()).select_from(content).where(content.c.owner == actor)) >= 500:
            raise SocialError("content_quota", 429)
        from . import website_routes
        body = {"archive": data.archive, "sha256": digest(data.archive), "hashPayload": data.hashPayload, "distanceMeters": route["distanceMeters"],
                # The owner's bicino.com library card; public_content and ride snapshots strip it.
                "website": dict(website_routes.card_details(route), **(website or {}))}
        item = {"id": identifier(), "owner": actor, "kind": "route", "title": data.title,
                "visibility": data.visibility, "revision": 1,
                "body": body, "source": None, "created": self.now(), "fingerprint": fingerprint}
        c.execute(content.insert().values(**item))
        return item

    # The account route library: one private row per app route ID, synced
    # between the iPhone app and bicino.com. `content.source` holds the route
    # ID, so (owner, kind, source) uniqueness gives one row per route.
    LIBRARY_QUOTA = 500

    @staticmethod
    def library_source(route_id):
        return LIBRARY_SOURCE_PREFIX + str(uuid.UUID(route_id)).upper()

    @staticmethod
    def is_library_row(item):
        return (item.get("kind") == "route" and isinstance(item.get("source"), str)
                and item["source"].startswith(LIBRARY_SOURCE_PREFIX))

    def library_row(self, c, actor, route_id):
        try:
            source = self.library_source(route_id)
        except ValueError:
            raise SocialError("not_found", 404) from None
        item = c.execute(select(content).where(and_(content.c.owner == actor, content.c.kind == "route",
                                                    content.c.source == source))).mappings().first()
        if item is None:
            raise SocialError("not_found", 404)
        return dict(item)

    def put_library_route(self, c, actor, route_id, data, extras=None):
        """Create or replace the library row for one route ID.

        Identical content only updates the title. A newer route revision (for
        example a reloaded Strava route) replaces the archive and keeps the
        owner's website card fields. An older revision is refused.
        """
        self.db.lock(c, actor)
        self.active(c, actor)
        archive, route = self.parse_route_upload(data.archive, data.hashPayload, library=True)
        if str(uuid.UUID(route["id"])).upper() != str(uuid.UUID(route_id)).upper():
            raise SocialError("route_id_mismatch")
        source = self.library_source(route_id)
        existing = c.execute(select(content).where(and_(content.c.owner == actor, content.c.kind == "route",
                                                        content.c.source == source))).mappings().first()
        from . import website_routes
        library = {"routeID": str(uuid.UUID(route_id)).upper(), "contentHash": archive["contentHash"],
                   "routeRevision": route["revision"], "providerID": route["provider"]["providerID"]}
        if existing is not None:
            previous = existing["body"].get("library") or {}
            if previous.get("contentHash") == archive["contentHash"]:
                if data.title != existing["title"]:
                    c.execute(update(content).where(content.c.id == existing["id"]).values(
                        title=data.title, revision=existing["revision"] + 1))
                return dict(row(c, content, content.c.id == existing["id"]))
            if route["revision"] <= previous.get("routeRevision", 0):
                raise SocialError("stale_route_revision", 409)
            card = dict(existing["body"].get("website") or {})
        else:
            if c.scalar(select(func.count()).select_from(content).where(content.c.owner == actor)) >= self.LIBRARY_QUOTA:
                raise SocialError("content_quota", 429)
            card = {"favorite": False}
        card.update(website_routes.card_details(route))
        for key, value in (extras or {}).items():
            if value is not None:
                card[key] = value
        body = {"archive": data.archive, "sha256": digest(data.archive), "hashPayload": data.hashPayload,
                "distanceMeters": route["distanceMeters"], "website": card, "library": library}
        values = {"title": data.title, "body": body, "fingerprint": route_fingerprint(route["points"])}
        if existing is not None:
            c.execute(update(content).where(content.c.id == existing["id"]).values(
                revision=existing["revision"] + 1, **values))
            return dict(row(c, content, content.c.id == existing["id"]))
        item = {"id": identifier(), "owner": actor, "kind": "route", "visibility": "private", "revision": 1,
                "source": source, "created": self.now(), **values}
        c.execute(content.insert().values(**item))
        return item

    def rename_library_route(self, c, actor, route_id, title):
        self.db.lock(c, actor)
        self.active(c, actor)
        item = self.library_row(c, actor, route_id)
        if title != item["title"]:
            c.execute(update(content).where(content.c.id == item["id"]).values(title=title, revision=item["revision"] + 1))
        return dict(row(c, content, content.c.id == item["id"]))

    def delete_library_route(self, c, actor, route_id, *, expected=None):
        self.db.lock(c, actor)
        item = self.library_row(c, actor, route_id)
        if expected is not None and expected != (item["id"], item["revision"]):
            raise SocialError("library_route_changed", 409)
        return self.delete_content(c, actor, item["id"])

    def library_routes(self, c, actor):
        """Lean sync rows: no archives leave the database."""
        query = (select(content.c.id, content.c.source, content.c.title, content.c.revision, content.c.created,
                        content.c.body["library"].label("library"))
                 .where(and_(content.c.owner == actor, content.c.kind == "route",
                             content.c.source.like(LIBRARY_SOURCE_PREFIX + "%")))
                 .order_by(content.c.created, content.c.id).limit(self.LIBRARY_QUOTA))
        items = []
        for value in c.execute(query).mappings():
            library = value["library"] if isinstance(value["library"], dict) else {}
            items.append({"id": value["id"], "routeID": value["source"][len(LIBRARY_SOURCE_PREFIX):],
                          "title": value["title"], "revision": value["revision"], "created": value["created"],
                          "contentHash": library.get("contentHash"), "routeRevision": library.get("routeRevision"),
                          "providerID": library.get("providerID")})
        return items

    def upload_activity(self, c, actor, data):
        self.db.lock(c, actor)
        account = self.active(c, actor)
        if data.movingSeconds > data.elapsedSeconds:
            raise SocialError("invalid_duration")
        try:
            result = sanitize_track([p.model_dump() for p in data.points], account["privacy"].get("zones", []))
        except ValueError:
            raise SocialError("invalid_track") from None
        if not result["segments"]:
            raise SocialError("track_hidden_by_privacy")
        # No full-track distance, endpoints, metadata, or raw track is persisted.
        result.update(movingSeconds=data.movingSeconds, elapsedSeconds=data.elapsedSeconds)
        existing = c.execute(select(content).where(and_(content.c.owner == actor,
            content.c.kind == "activity", content.c.source == data.sourceID))).mappings().first()
        if not existing and c.scalar(select(func.count()).select_from(content).where(content.c.owner == actor)) >= 500:
            raise SocialError("content_quota", 429)
        item = {"id": existing["id"] if existing else identifier(), "owner": actor, "kind": "activity",
                "title": data.title, "visibility": data.visibility,
                "revision": existing["revision"]+1 if existing else 1, "body": result,
                "source": data.sourceID, "created": self.now()}
        upsert(c, content, item, ["owner", "kind", "source"], item)
        if data.visibility != "link":
            c.execute(delete(links).where(links.c.content == item["id"]))
        return item

    def edit_content(self, c, actor, content_id, data):
        self.db.lock(c, actor)
        item = self.content_read(c, actor, content_id)
        if item["owner"] != actor:
            raise SocialError("not_found", 404)
        if self.is_library_row(item) and data.visibility != "private":
            raise SocialError("library_route_private", 409)
        if data.revision != item["revision"]:
            raise SocialError("version_conflict", 409)
        if item["body"].get("needsReprocessing"):
            raise SocialError("privacy_reprocessing_required", 409)
        c.execute(update(content).where(content.c.id == content_id).values(title=data.title,
                  visibility=data.visibility, revision=item["revision"]+1))
        if data.visibility != "link":
            c.execute(delete(links).where(links.c.content == content_id))
        return self.content_read(c, actor, content_id)

    def delete_content(self, c, actor, content_id):
        self.db.lock(c, actor)
        item = row(c, content, content.c.id == content_id)
        if item["owner"] != actor:
            raise SocialError("not_found", 404)
        c.execute(delete(links).where(links.c.content == content_id))
        c.execute(delete(content).where(content.c.id == content_id))
        return {"deleted": True}

    def share(self, c, actor, data):
        self.db.lock(c, actor)
        item = self.content_read(c, actor, data.contentID)
        if item["owner"] != actor or item["visibility"] != "link":
            raise SocialError("link_visibility_required", 409)
        secret, link_id = secrets.token_urlsafe(32), identifier()
        c.execute(links.insert().values(id=link_id, owner=actor, content=item["id"], digest=digest(secret),
                                       expires=self.now()+data.expiresIn))
        return {"id": link_id, "url": f"https://bicino.com/social/shared#{secret}",
                "expiresAt": self.now()+data.expiresIn}

    def require_room_capacity(self, c, actor):
        count = c.scalar(select(func.count()).select_from(members.join(rides, members.c.ride == rides.c.id)).where(and_(
            members.c.account == actor, members.c.status == "accepted",
            rides.c.status.in_(["planned", "active"]), rides.c.expires > self.now())))
        if count >= 25:
            raise SocialError("active_ride_limit", 409)

    def create_ride(self, c, actor, data):
        self.db.lock(c, actor)
        self.require_room_capacity(c, actor)
        source = self.content_read(c, actor, data.routeID)
        if source["owner"] != actor:
            raise SocialError("route_owner_required", 403)
        if source["kind"] != "route":
            raise SocialError("route_required")
        if self.is_library_row(source):
            # The app shares a snapshot of its own copy; library rows stay private.
            raise SocialError("library_route_private", 409)
        code, ride_id = secrets.token_urlsafe(24), identifier()
        start = data.startsAt if data.startsAt is not None else self.now()
        if not self.now()-3600 <= start <= self.now()+30*86400:
            raise SocialError("invalid_start")
        c.execute(rides.insert().values(id=ride_id, owner=actor, title=data.title,
            route=shareable_body(source["body"]), status="planned", starts=start, expires=start+86400,
            code=digest(code), created=self.now(),
            fingerprint=source.get("fingerprint") or archive_fingerprint(source["body"])))
        c.execute(members.insert().values(ride=ride_id, account=actor, status="accepted", sharing=False,
                  stats=False, sequence=-1, live=None, epoch=identifier()))
        return dict(self.ride_read(c, actor, ride_id), joinCode=code)

    def require_member(self, c, actor, ride_id):
        self.active(c, actor)
        ride = row(c, rides, rides.c.id == ride_id)
        if ride["status"] in {"ended", "expired"} or ride["expires"] <= self.now():
            raise SocialError("ride_ended", 410)
        self.pair_allowed(c, actor, ride["owner"])
        member = row(c, members, and_(members.c.ride == ride_id, members.c.account == actor))
        if member["status"] != "accepted":
            raise SocialError("membership_required", 403)
        return ride, member

    def ride_read(self, c, actor, ride_id):
        ride, me = self.require_member(c, actor, ride_id)
        roster, live = [], []
        for m in c.execute(select(members).where(and_(members.c.ride == ride_id,
                                                       members.c.status == "accepted"))).mappings():
            if self.blocked(c, actor, m["account"]):
                continue
            person = row(c, accounts, accounts.c.id == m["account"])
            if person["state"] != "active":
                continue
            profile = {"id": person["id"], "displayName": person["name"], "avatarID": person["avatar"]}
            roster.append(profile)
            if m["sharing"] and m["lease"] and m["lease"] > self.now() and m["live"] and m["received"] is not None and self.now()-m["received"] < 60:
                state = dict(m["live"])
                state.pop("epoch", None)
                state.update(profile=profile, receivedAt=m["received"], age=max(0, self.now()-state["capturedAt"]))
                if state["age"] < 60:
                    live.append(state)
        return {"id": ride_id, "title": ride["title"], "owner": ride["owner"],
                "status": ride["status"], "expiresAt": ride["expires"], "route": ride["route"],
                "members": roster, "riders": live, "sharing": bool(me["sharing"] and me["lease"] and me["lease"] > self.now()), "stats": me["stats"],
                "epoch": me["epoch"], "sharingExpiresAt": me["lease"], "serverTime": self.now()}

    def invite(self, c, actor, data):
        self.db.lock(c, actor, data.profileID)
        ride, _ = self.require_member(c, actor, data.rideID)
        self.pair_allowed(c, actor, data.profileID)
        if ride["owner"] != actor or not self.friends(c, actor, data.profileID):
            raise SocialError("friend_invitation_required", 403)
        if not self.active(c, data.profileID)["privacy"].get("invitations", True):
            raise SocialError("invitations_disabled", 403)
        where = and_(invites.c.ride == data.rideID, invites.c.recipient == data.profileID)
        if c.scalar(select(members.c.status).where(and_(members.c.ride == data.rideID,
                members.c.account == data.profileID))) == "accepted":
            raise SocialError("already_member", 409)
        existing = c.execute(select(invites).where(where)).mappings().first()
        if existing and existing["status"] == "declined":
            # The recipient's refusal stands. They can still join voluntarily by code.
            raise SocialError("invitation_declined", 409)
        if existing and existing["status"] == "pending":
            return dict(existing)  # Idempotent repeat: no new invitation or alert.
        notified = existing["notified"] if existing else None
        alert = notified is None or self.now()-notified >= self.INVITE_ALERT_INTERVAL
        item = {"id": identifier(), "ride": data.rideID, "sender": actor, "recipient": data.profileID,
                "status": "pending", "expires": ride["expires"],
                "notified": self.now() if alert else notified}
        upsert(c, invites, item, ["ride", "recipient"], item)
        if alert:
            self.emit(c, data.profileID, "ride_invite", {"rideID": data.rideID})
        return dict(row(c, invites, where))

    def join(self, c, actor, ride_id, *, invited=False):
        ride = row(c, rides, rides.c.id == ride_id)
        self.db.lock(c, actor, ride["owner"])
        if ride["expires"] <= self.now() or ride["status"] not in {"planned", "active"}:
            raise SocialError("ride_closed", 410)
        self.pair_allowed(c, actor, ride["owner"])
        existing = c.execute(select(members).where(and_(members.c.ride == ride_id,
                                                        members.c.account == actor))).mappings().first()
        if existing and existing["status"] == "removed" and not invited:
            raise SocialError("new_invitation_required", 403)
        roster = list(c.scalars(select(members.c.account).where(and_(members.c.ride == ride_id,
                                                                    members.c.status == "accepted"))))
        if len(roster) >= 25 and actor not in roster:
            raise SocialError("ride_full", 409)
        if any(self.blocked(c, actor, other) for other in roster):
            raise SocialError("ride_unavailable", 403)
        if not existing or existing["status"] != "accepted":
            self.require_room_capacity(c, actor)
            values = {"ride": ride_id, "account": actor, "status": "accepted", "sharing": False,
                      "stats": False, "sequence": -1, "live": None, "received": None, "epoch": identifier()}
            upsert(c, members, values, ["ride", "account"], values)
        # Membership hands over the organizer's route snapshot.
        self.expose(c, actor, ride["fingerprint"], ride["owner"])
        c.execute(update(invites).where(and_(invites.c.ride == ride_id, invites.c.recipient == actor,
                                             invites.c.status == "pending")).values(status="accepted"))
        return self.ride_read(c, actor, ride_id)

    def friend_consent_read(self, c, actor, target):
        self.db.lock(c, actor, target)
        self.pair_allowed(c, actor, target)
        if actor == target or not self.friends(c, actor, target):
            raise SocialError("friendship_required", 403)
        insert_ignore(c, friend_shares, [{"owner": actor, "recipient": target,
            "epoch": identifier(), "stats": False, "sequence": -1}], ["owner", "recipient"])
        share = row(c, friend_shares, and_(friend_shares.c.owner == actor, friend_shares.c.recipient == target))
        return {"profileID": target, "epoch": share["epoch"],
                "sharing": bool(share["lease"] and share["lease"] > self.now()),
                "sharingExpiresAt": share["lease"], "serverTime": self.now()}

    def friend_consent(self, c, actor, target, data):
        current = self.friend_consent_read(c, actor, target)
        if data.epoch != current["epoch"]:
            raise SocialError("consent_changed", 409)
        if data.location:
            count = c.scalar(select(func.count()).select_from(friend_shares).where(and_(
                friend_shares.c.owner == actor, friend_shares.c.recipient != target,
                friend_shares.c.lease > self.now())))
            if count >= 100:
                raise SocialError("sharing_limit", 409)
        c.execute(update(friend_shares).where(and_(friend_shares.c.owner == actor, friend_shares.c.recipient == target))
                  .values(epoch=identifier(), lease=self.now()+self.MAX_SHARING_SECONDS if data.location else None,
                          stats=data.location and data.stats, sequence=-1, live=None, received=None))
        return self.friend_consent_read(c, actor, target)

    def stop_friend_sharing(self, c, actor):
        self.db.lock(c, actor)
        c.execute(delete(friend_shares).where(friend_shares.c.owner == actor))
        return {"status": "stopped"}

    def friend_snapshot(self, c, actor):
        self.active(c, actor)
        outgoing, riders = [], []
        for share in c.execute(select(friend_shares).where(and_(
                or_(friend_shares.c.owner == actor, friend_shares.c.recipient == actor),
                friend_shares.c.lease > self.now()))).mappings():
            other = share["recipient"] if share["owner"] == actor else share["owner"]
            person = row(c, accounts, accounts.c.id == other)
            if person["state"] != "active" or self.blocked(c, actor, other) or not self.friends(c, actor, other):
                continue
            if share["owner"] == actor:
                outgoing.append({"profileID": other, "epoch": share["epoch"], "sharing": True,
                                 "sharingExpiresAt": share["lease"], "serverTime": self.now()})
            elif share["live"] and share["received"] is not None and self.now()-share["received"] < 60:
                state = dict(share["live"])
                state.update(profile=self.profile(c, actor, other), receivedAt=share["received"],
                             age=max(0, self.now()-state["capturedAt"]))
                if state["age"] < 60:
                    riders.append(state)
        return {"outgoing": outgoing, "riders": riders, "serverTime": self.now()}

    def publish_friends(self, c, actor, data):
        # Same canonical account locks as block/unfriend/consent: those operations
        # cannot race a publication into resurrecting revoked visibility.
        self.db.lock(c, actor, *data.epochs)
        self.active(c, actor)
        payload = data.model_dump(exclude_none=True, exclude={"epochs"})
        if not self.now()-30 <= data.capturedAt <= self.now()+5:
            raise SocialError("stale_state", 409)
        accepted = []
        for target, epoch in data.epochs.items():
            share = c.execute(select(friend_shares).where(and_(friend_shares.c.owner == actor,
                friend_shares.c.recipient == target))).mappings().first()
            if not share or share["epoch"] != epoch or not share["lease"] or share["lease"] <= self.now():
                continue
            person = row(c, accounts, accounts.c.id == target)
            if person["state"] != "active" or self.blocked(c, actor, target) or not self.friends(c, actor, target):
                continue
            if data.sequence <= share["sequence"]:
                continue
            if share["received"] is not None and self.now()-share["received"] < 2:
                raise SocialError("publish_rate", 429)
            state = dict(payload)
            if not share["stats"]:
                for key in ("speed", "distanceMeters", "movingSeconds", "elapsedSeconds", "elevationGainMeters"):
                    state.pop(key, None)
            c.execute(update(friend_shares).where(and_(friend_shares.c.owner == actor, friend_shares.c.recipient == target))
                      .values(sequence=data.sequence, live=state, received=self.now()))
            accepted.append(target)
        return {"accepted": accepted}

    def consent(self, c, actor, ride_id, data):
        self.db.lock(c, actor)
        ride, member = self.require_member(c, actor, ride_id)
        if data.epoch != member["epoch"]:
            raise SocialError("consent_changed", 409)
        if data.location and ride["starts"] > self.now()+3600:
            raise SocialError("ride_not_started", 409)
        c.execute(update(members).where(and_(members.c.ride == ride_id, members.c.account == actor))
                  .values(sharing=data.location, stats=data.location and data.stats, live=None,
                          sequence=-1, epoch=identifier(), received=None,
                          lease=min(ride["expires"], self.now()+self.MAX_SHARING_SECONDS) if data.location else None))
        if data.location:
            c.execute(update(rides).where(rides.c.id == ride_id).values(status="active"))
        return self.ride_read(c, actor, ride_id)

    def publish(self, c, actor, ride_id, data):
        self.db.lock(c, actor)
        ride, member = self.require_member(c, actor, ride_id)
        if not member["sharing"] or not member["lease"] or member["lease"] <= self.now() or data.epoch != member["epoch"]:
            raise SocialError("sharing_disabled", 403)
        if data.sequence <= member["sequence"] or not self.now()-30 <= data.capturedAt <= self.now()+5:
            raise SocialError("stale_state", 409)
        if member["received"] and self.now()-member["received"] < 2:
            raise SocialError("publish_rate", 429)
        payload = data.model_dump(exclude_none=True)
        route = json.loads(ride["route"]["archive"])["route"]
        previous = member["live"] or {}
        elapsed = data.capturedAt-previous.get("capturedAt", data.capturedAt)
        continuity = previous.get("routeProgressMeters") if 0 < elapsed <= 30 else None
        progress = route_progress(route["points"], payload, continuity, elapsed if continuity is not None else None)
        if progress is not None:
            payload["routeProgressMeters"] = progress
            payload["routeHash"] = ride["route"]["sha256"]
        if not member["stats"]:
            for key in ("speed", "distanceMeters", "movingSeconds", "elapsedSeconds", "elevationGainMeters"):
                payload.pop(key, None)
        c.execute(update(members).where(and_(members.c.ride == ride_id, members.c.account == actor))
                  .values(sequence=data.sequence, live=payload, received=self.now()))
        return {"accepted": data.sequence}

    def leave(self, c, actor, ride_id, end=False):
        self.db.lock(c, actor)
        ride = row(c, rides, rides.c.id == ride_id)
        if ride["owner"] == actor:
            end = True
        if end and ride["owner"] != actor:
            raise SocialError("owner_required", 403)
        condition = members.c.ride == ride_id
        if not end:
            condition = and_(condition, members.c.account == actor)
        c.execute(update(members).where(condition).values(status="left", sharing=False, stats=False, live=None))
        if end:
            route = dict(ride["route"])
            if asset := route.pop("invitePreviewAssetID", None):
                self.emit(c, actor, "delete_media", {"assetID": asset})
            c.execute(update(rides).where(rides.c.id == ride_id).values(status="ended", route=route))
            c.execute(update(invites).where(invites.c.ride == ride_id).values(status="revoked"))
        return {"status": "ended" if end else "left"}

    def begin_deletion(self, c, actor, receipt_digest=None):
        self.db.lock(c, actor)
        if receipt_digest:
            # Committed atomically with the deletion: only an accepted request has
            # a receipt, and only the client holding its secret can resolve it.
            c.execute(deletion_receipts.insert().values(digest=receipt_digest, account=actor, created=self.now()))
        c.execute(delete(friend_shares).where(or_(friend_shares.c.owner == actor, friend_shares.c.recipient == actor)))
        c.execute(update(accounts).where(accounts.c.id == actor).values(state="deleting", avatar=None,
                  username=None, name="Deleted rider", privacy={}, version=accounts.c.version+1))
        c.execute(update(members).where(members.c.account == actor).values(status="left", live=None, sharing=False))
        for ride_id in c.scalars(select(rides.c.id).where(rides.c.owner == actor)):
            self.leave(c, actor, ride_id, end=True)
        c.execute(delete(links).where(links.c.owner == actor))
        c.execute(update(invites).where(or_(invites.c.sender == actor, invites.c.recipient == actor)).values(status="revoked"))
        c.execute(delete(devices).where(devices.c.owner == actor))
        self.emit(c, actor, "delete_account", {})
        return {"status": "deleting"}

    def deletion_receipt(self, c, receipt):
        account = c.scalar(select(deletion_receipts.c.account).where(deletion_receipts.c.digest == digest(receipt)))
        state = c.scalar(select(accounts.c.state).where(accounts.c.id == account)) if account else None
        if state not in {"deleting", "deleted"}:
            # Unknown receipts and missing accounts are never evidence of deletion.
            raise SocialError("unknown_receipt", 404)
        return {"status": state, "profileID": account}

    def bind_device(self, c, actor, installation, data):
        """Bind this app installation's push token to the actor.

        The installation secret, not knowledge of an installation ID or token,
        authorizes taking over a binding. A proven installation can move from a
        signed-out or switched account to the current one; a token bound by a
        different installation stays with its owner unless that owner is the actor.
        """
        current = c.execute(select(devices).where(devices.c.id == installation)).mappings().first()
        self.db.lock(c, actor, *([current["owner"]] if current else []))
        current = c.execute(select(devices).where(devices.c.id == installation)).mappings().first()
        proof = digest(data.secret)
        if current and not hmac.compare_digest(current["secret_digest"], proof):
            raise SocialError("notification_binding_in_use", 409)
        holder = c.execute(select(devices).where(and_(devices.c.token == data.token,
                                                      devices.c.id != installation))).mappings().first()
        if holder:
            if holder["owner"] != actor:
                raise SocialError("notification_binding_in_use", 409)
            # The same account reinstalled this app under a new installation identity.
            c.execute(delete(devices).where(devices.c.id == holder["id"]))
        values = {"owner": actor, "token": data.token, "environment": data.environment, "secret_digest": proof}
        if current:
            c.execute(update(devices).where(devices.c.id == installation).values(**values))
        else:
            c.execute(devices.insert().values(id=installation, **values))
        return {"registered": True, "id": installation, "owner": actor}

    def release_device(self, c, installation, data):
        """Remove a binding with the installation secret, even after forced sign-out.

        The expected owner prevents a delayed release for a previous account from
        removing a binding that was already handed to the next account. The same
        response is returned whether or not anything matched.
        """
        current = c.execute(select(devices).where(devices.c.id == installation)).mappings().first()
        if (current and current["owner"] == data.owner
                and hmac.compare_digest(current["secret_digest"], digest(data.secret))):
            c.execute(delete(devices).where(and_(devices.c.id == installation, devices.c.owner == data.owner)))
        return {"released": True}
