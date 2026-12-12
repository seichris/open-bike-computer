"""What Strava's answers to an upload mean.

One table serves the answer to the post (read by the app) and the upload
status (read by this server). The app builds the same table in Swift, and the
shared test answers in ``protocol/fixtures/strava-upload-outcomes-v1.json``
keep the two alike. The first row that fits decides:

1. "The created activity has been deleted." in ``status`` or ``error``:
   deleted on Strava.
2. "duplicate of" in ``error``, ``status`` or the codes of Strava's error
   envelope, whatever the HTTP status: the duplicate rule, with the activity
   number from the text or a link in it, if one can be read.
3. An activity ID (2xx): on Strava.
4. An upload ID and no error (2xx): being confirmed.
5. An ``error`` the table knows as a problem with the file: not sent. On an
   answer that is not 2xx, ``status`` counts as the error when ``error`` is
   empty: Strava's uploads page says a refused post describes its error there.
6. Any other such text: unclear.
7. 400, 409, 413, 415 or 422: the post was not accepted. Does not occur on a
   status read, where it is unclear.
8. 401 or 403: the token was refused; Strava took nothing.
9. 429: Strava's limits; Strava took nothing.
10. 404: unclear on the post; on a status read, no answer for this upload.
11. Anything else (a 5xx, a 2xx without an upload ID): unclear on the post;
    the status read is repeated.

An answer that is not UTF-8 JSON, is over 64 KiB, or nests arrays and objects
more than 32 deep counts as no answer: unclear on the post, read again on a
status read.

Wording is matched after JSON and HTML escapes are undone, without regard to
case. Nothing of Strava's wording leaves this module: the result is one of
Bicino's own codes and, at most, an activity number.
"""

from __future__ import annotations

import html
import json
import re
from dataclasses import dataclass
from typing import Literal

Place = Literal["post", "status"]

DELETED_ON_STRAVA = "deletedOnStrava"
DUPLICATE = "duplicate"
ON_STRAVA = "onStrava"
BEING_CONFIRMED = "beingConfirmed"
FILE_UNREADABLE = "fileUnreadable"
UNCLEAR = "unclear"
FILE_NOT_ACCEPTED = "fileNotAccepted"
TOKEN_REFUSED = "tokenRefused"
RATE_LIMITED = "rateLimited"
NO_ANSWER_FOR_UPLOAD = "noAnswerForUpload"
READ_AGAIN = "readAgain"

OUTCOMES = (
    DELETED_ON_STRAVA,
    DUPLICATE,
    ON_STRAVA,
    BEING_CONFIRMED,
    FILE_UNREADABLE,
    UNCLEAR,
    FILE_NOT_ACCEPTED,
    TOKEN_REFUSED,
    RATE_LIMITED,
    NO_ANSWER_FOR_UPLOAD,
    READ_AGAIN,
)

_DELETED_WORDING = "the created activity has been deleted."
_DUPLICATE_WORDING = "duplicate of"
# Wording Strava uses for a file it cannot read. Neither Strava's pages nor the
# Strava test showed one yet, so the list starts empty: an unknown wording
# could be a duplicate or a deletion in new words, and is unclear. New wording
# is learned with the probe on a test account, never from riders' answers.
KNOWN_FILE_PROBLEMS: tuple[str, ...] = ()
_REFUSED_POST_STATUSES = frozenset({400, 409, 413, 415, 422})
# A whole number only: 21 digits or more is no Strava ID, and "inactivity 5"
# names no activity.
_ACTIVITY_NUMBER = re.compile(r"(?:/activities/|(?<![a-z])activity\s+)([1-9][0-9]{0,19})(?![0-9])")
_JSON_ESCAPE = re.compile(r"\\(?:u([0-9a-fA-F]{4})|([\"\\/bfnrt]))")
_JSON_SIMPLE = {"b": "\b", "f": "\f", "n": "\n", "r": "\r", "t": "\t"}
MAXIMUM_ANSWER_BYTES = 64 * 1024
# Strava's answers are flat. Anything nested deeper is no answer, decided
# before parsing so that every parser (and the app's) gives the same result.
MAXIMUM_ANSWER_DEPTH = 32


@dataclass(frozen=True)
class StravaUploadOutcome:
    outcome: str
    # Strava's activity: the created one (on Strava) or the one a duplicate
    # answer names. A string, because Strava's IDs exceed 53 bits.
    activity_id: str | None = None
    # The upload this answer is about, from a 2xx answer.
    upload_id: str | None = None


def classify(place: Place, http_status: int, body: bytes) -> StravaUploadOutcome:
    """Bicino's meaning of one answer from Strava's uploads endpoint."""
    if place not in ("post", "status"):
        raise ValueError("Strava answer place is invalid")
    document = _document(body)
    error = _text(document.get("error"))
    status_text = _text(document.get("status"))
    envelope = _envelope_text(document.get("errors"))
    successful = 200 <= http_status < 300
    # A refused answer may describe its problem in ``status`` instead.
    problem = error or ("" if successful else status_text)

    if _DELETED_WORDING in error or _DELETED_WORDING in status_text:
        return StravaUploadOutcome(DELETED_ON_STRAVA)
    for text in (error, status_text, envelope):
        if _DUPLICATE_WORDING in text:
            tail = text[text.index(_DUPLICATE_WORDING) + len(_DUPLICATE_WORDING):]
            match = _ACTIVITY_NUMBER.search(tail)
            return StravaUploadOutcome(DUPLICATE, activity_id=match.group(1) if match else None)
    upload_id = _identifier(document.get("id_str"), document.get("id")) if successful else None
    if successful:
        activity_id = _identifier(None, document.get("activity_id"))
        if activity_id is not None:
            return StravaUploadOutcome(ON_STRAVA, activity_id=activity_id, upload_id=upload_id)
        if upload_id is not None and not error:
            return StravaUploadOutcome(BEING_CONFIRMED, upload_id=upload_id)
    if problem:
        if any(known in problem for known in KNOWN_FILE_PROBLEMS):
            return StravaUploadOutcome(FILE_UNREADABLE, upload_id=upload_id)
        return StravaUploadOutcome(UNCLEAR, upload_id=upload_id)
    if http_status in _REFUSED_POST_STATUSES:
        return StravaUploadOutcome(FILE_NOT_ACCEPTED if place == "post" else UNCLEAR)
    if http_status in (401, 403):
        return StravaUploadOutcome(TOKEN_REFUSED)
    if http_status == 429:
        return StravaUploadOutcome(RATE_LIMITED)
    if http_status == 404:
        return StravaUploadOutcome(UNCLEAR if place == "post" else NO_ANSWER_FOR_UPLOAD)
    return StravaUploadOutcome(UNCLEAR if place == "post" else READ_AGAIN)


def _document(body: bytes) -> dict[str, object]:
    if len(body) > MAXIMUM_ANSWER_BYTES:
        return {}
    try:
        text = body.decode("utf-8")
    except UnicodeDecodeError:
        return {}
    if _depth(text) > MAXIMUM_ANSWER_DEPTH:
        return {}
    try:
        value = json.loads(text)
    except (ValueError, RecursionError):
        return {}
    return value if isinstance(value, dict) else {}


def _envelope_text(errors: object) -> str:
    """The codes and fields of Strava's error envelope (``errors``), as text."""
    if not isinstance(errors, list):
        return ""
    return " ".join(
        _text(item.get(key))
        for item in errors[:16] if isinstance(item, dict)
        for key in ("code", "field")
    )


def _depth(text: str) -> int:
    """How deeply arrays and objects nest, outside strings."""
    depth = deepest = 0
    in_string = escaped = False
    for character in text:
        if in_string:
            if escaped:
                escaped = False
            elif character == "\\":
                escaped = True
            elif character == '"':
                in_string = False
        elif character == '"':
            in_string = True
        elif character in "[{":
            depth += 1
            deepest = max(deepest, depth)
        elif character in "]}":
            depth -= 1
    return deepest


def _text(value: object) -> str:
    """Strava's text with JSON and HTML escapes undone, in lower case."""
    if not isinstance(value, str):
        return ""
    text = value
    # Escapes can be nested (HTML inside a JSON-escaped string, or the other
    # way round). Undo both until the text stops changing.
    for _ in range(4):
        undone = html.unescape(_JSON_ESCAPE.sub(_json_unescape, text))
        if undone == text:
            break
        text = undone
    return text.lower()


def _json_unescape(match: re.Match[str]) -> str:
    if match.group(1) is not None:
        return chr(int(match.group(1), 16))
    character = match.group(2)
    return _JSON_SIMPLE.get(character, character)


def _identifier(text: object, number: object) -> str | None:
    """A positive Strava ID, preferring its string form."""
    if isinstance(text, str) and re.fullmatch(r"[1-9][0-9]{0,19}", text):
        return text
    if isinstance(number, int) and not isinstance(number, bool) and 0 < number < 10**20:
        return str(number)
    return None
