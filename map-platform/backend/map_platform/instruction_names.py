"""Keeps, in a route instruction, the street names the rider can read.

Valhalla prints every name it stores for a street, joined by "/": "Turn left
onto 外堀通り/Sotobori Street/405." It never chooses between them by the
request's language. This module does: of the names of one street it keeps
those in the script the rider's language is written in, and falls back to
Latin, then to whatever there is.

- A road number ("405", "D71") always stays, and never costs a name its
  place: "شارع المركز المالي/D71" is left alone.
- A name with no readable counterpart stays as it is. Nothing is
  transliterated here.
- Names in the same script are all kept: "Rue de la Colline/Heuvelstraat".

The street names of a maneuver come from its ``street_names`` and
``begin_street_names``. Valhalla 3.9.2 does not list junction names and the
names on guide signs ("Turn right at 四谷見附/Yotsuya Mitsuke."), so for
those the text itself is read: a run in a script that neither the rider nor
the instruction's own wording uses goes when the name beside it, across a
"/", is one the rider reads better.

The street a maneuver turns onto is also given apart from the sentence
(``InstructionNames.street``), with the same choice of names, so that the
app can write the sentence in its own words.
"""

from __future__ import annotations

import re
import unicodedata
from functools import lru_cache
from typing import Any, Mapping, Sequence

LATIN = "LATIN"
# The first word of a letter's Unicode name is its script, except for these.
_SCRIPT_ALIASES = {
    "CJK": "HAN",
    "IDEOGRAPHIC": "HAN",
    "KANGXI": "HAN",
    "HIRAGANA": "KANA",
    "KATAKANA": "KANA",
    "KATAKANA-HIRAGANA": "KANA",
}
# The scripts a language is written in, for the languages not written in
# Latin. A script subtag ("sr-Latn", "zh-Hant") wins over the language.
_LANGUAGE_SCRIPTS = {
    **dict.fromkeys(("ar", "fa", "ur", "ps", "ckb", "ug", "sd"), ("ARABIC",)),
    **dict.fromkeys(("he", "yi"), ("HEBREW",)),
    **dict.fromkeys(("ru", "uk", "be", "bg", "mk", "sr", "kk", "ky", "mn", "tg"), ("CYRILLIC",)),
    **dict.fromkeys(("zh", "yue"), ("HAN",)),
    **dict.fromkeys(("hi", "mr", "ne"), ("DEVANAGARI",)),
    **dict.fromkeys(("am", "ti"), ("ETHIOPIC",)),
    "el": ("GREEK",),
    "ja": ("HAN", "KANA"),
    "ko": ("HANGUL",),
    "th": ("THAI",),
    "bn": ("BENGALI",),
    "ta": ("TAMIL",),
    "te": ("TELUGU",),
    "kn": ("KANNADA",),
    "ml": ("MALAYALAM",),
    "gu": ("GUJARATI",),
    "pa": ("GURMUKHI",),
    "si": ("SINHALA",),
    "km": ("KHMER",),
    "lo": ("LAO",),
    "my": ("MYANMAR",),
    "ka": ("GEORGIAN",),
    "hy": ("ARMENIAN",),
}
_SUBTAG_SCRIPTS = {
    "latn": (LATIN,),
    "cyrl": ("CYRILLIC",),
    "arab": ("ARABIC",),
    "hans": ("HAN",),
    "hant": ("HAN",),
    "deva": ("DEVANAGARI",),
}
# Scripts whose wording joins a name without a space ("内堀通りです").
_UNSPACED_SCRIPTS = frozenset({"HAN", "KANA", "HANGUL", "THAI", "LAO", "KHMER", "MYANMAR"})
# A road number: up to three capital letters, digits, and at most one letter
# after ("405", "D71", "E 11", "N340a"). "Rue 12" is a name.
_ROAD_NUMBER = re.compile(r"(?P<letters>[^\W\d_]{0,3})[ -]?\d+[^\W\d_]?")
_ROAD_NUMBER_SCRIPTS = frozenset({LATIN, "GREEK", "CYRILLIC"})
# What a name may hold besides letters, digits and marks.
_INSIDE_A_NAME = frozenset(
    " \N{NO-BREAK SPACE}-'\N{RIGHT SINGLE QUOTATION MARK}.()\N{MIDDLE DOT}\N{KATAKANA MIDDLE DOT}"
)
# Stands for the "/" between names that are already chosen while the rest of
# the text is read. A private-use character: no street is named with it.
_CHOSEN_SLASH = "\ue000"


@lru_cache(maxsize=8192)
def _script(character: str) -> str | None:
    """The script of a letter; None for a digit, a mark, a space or punctuation."""

    if not character.isalpha():
        return None
    first, _, rest = unicodedata.name(character, "").partition(" ")
    if first in ("FULLWIDTH", "HALFWIDTH"):
        first = rest.partition(" ")[0]
    if first in ("", "MODIFIER"):
        return None
    return _SCRIPT_ALIASES.get(first, first)


def language_scripts(language: str | None) -> tuple[str, ...]:
    """The scripts a BCP 47 language tag is written in; Latin when unknown."""

    subtags = (language or "").replace("_", "-").lower().split("-")
    for subtag in subtags[1:]:
        if len(subtag) == 4 and subtag in _SUBTAG_SCRIPTS:
            return _SUBTAG_SCRIPTS[subtag]
    return _LANGUAGE_SCRIPTS.get(subtags[0], (LATIN,))


def _name_script(name: str) -> str | None:
    """The script most of a name's letters are in; None for a road number."""

    counts: dict[str, int] = {}
    for character in name:
        script = _script(character)
        if script is not None:
            counts[script] = counts.get(script, 0) + 1
    if not counts:
        return None
    number = _ROAD_NUMBER.fullmatch(name.strip())
    if number and _ROAD_NUMBER_SCRIPTS.issuperset(counts) and not any(c.islower() for c in number["letters"]):
        return None
    return max(counts, key=counts.__getitem__)


def _single_names(names: Sequence[str]) -> list[str]:
    """``names`` with each name that holds two of them cut down to the one the list lacks.

    Some places write both names of a street into one: "海輝道 Hoi Fai Road"
    beside "海輝道" in Hong Kong, "Rue 12 زنقة" beside "زنقة 12" in Morocco.
    Such a name loses the words of the other listed name, in whatever order,
    when what is left is in another script. Numbers stay with both.
    """

    single: list[str] = []
    for name in names:
        words = name.split()
        for other in names:
            theirs = {_bare(word) for word in other.split() if _name_script(_bare(word)) is not None}
            left = [word for word in words if _bare(word) not in theirs]
            rest = " ".join(left).strip("-–,;/ ")
            if (
                other != name and theirs and len(left) < len(words)
                and theirs <= {_bare(word) for word in words}
                and _name_script(rest) not in (None, _name_script(other))
            ):
                words = rest.split()
        single.append(" ".join(words) if len(words) < len(name.split()) else name)
    return single


def _bare(word: str) -> str:
    return word.strip("()[]（）,;")


def _names(maneuver: Any, field: str) -> list[str] | None:
    """One street-name list of a maneuver, without anything that is no name; None when it has none."""

    names = maneuver.get(field) if isinstance(maneuver, Mapping) else None
    if not isinstance(names, list):
        return None
    return [name for name in names if isinstance(name, str) and name.strip() and _CHOSEN_SLASH not in name]


def _listed_names(maneuver: Any) -> list[list[str]]:
    """A maneuver's street-name lists, the street it starts on first."""

    lists = (_names(maneuver, field) for field in ("begin_street_names", "street_names"))
    return [names for names in lists if names is not None]


def _onto_names(maneuver: Any) -> list[str]:
    """The names of the street a maneuver turns onto, as Valhalla 3.9.2's "onto" prints them.

    ``begin_street_names`` is listed only where the street at the turn is
    named otherwise than the stretch after it, and the sentence then says
    "Turn left onto <begin_street_names>. Continue on <street_names>." A
    roundabout's exit is named the same way.
    """

    return _names(maneuver, "begin_street_names") or _names(maneuver, "street_names") or []


class InstructionNames:
    """Rewrites the instructions of one Valhalla leg for one rider.

    ``reader_language`` is the language the rider asked for and
    ``narrative_language`` the one Valhalla wrote the instructions in (its
    ``trip.language``); they differ when Valhalla has no wording for the
    rider's language and answers in English.
    """

    def __init__(self, maneuvers: Sequence[Any], reader_language: str | None, narrative_language: str | None):
        self._own = frozenset(language_scripts(reader_language or narrative_language))
        # Never taken out of the text as it is read: the instruction's own
        # words are in these. Valhalla falls back to English wording inside
        # some languages ("Turn اليمين onto").
        self._wording = frozenset(language_scripts(narrative_language or reader_language)) | {LATIN}
        self._lists = [_listed_names(maneuver) for maneuver in maneuvers]
        self._onto = [_onto_names(maneuver) for maneuver in maneuvers]

    def street(self, index: int) -> str | None:
        """The street maneuver ``index`` turns onto, with the names this rider reads; None when it lists none.

        The names are chosen and joined with "/" as in the instruction:
        "Sotobori Street/405" for a Latin reader of "外堀通り/Sotobori
        Street/405", "外堀通り/405" for a Japanese one. A list holding only
        names in other scripts keeps them.
        """

        names = self._onto[index]
        if not names:
            return None
        # With nothing around the names, every one of them is whole.
        chosen = self._choose_among(names, self._better_names(self._lists[index]), "", "")
        street = "/".join(chosen or names).strip()
        return street or None

    def instruction(self, index: int, text: str) -> str:
        """``text``, the instruction of maneuver ``index``, with the names this rider reads."""

        if text.isascii() or _CHOSEN_SLASH in text:
            # Nothing but Latin: there is no other name to prefer or to drop.
            return text
        # A roundabout's first instruction names the street of the next one.
        nearby = [
            name
            for lists in self._lists[max(index - 1, 0): index + 2]
            for names in lists
            for name in names
        ]
        chosen = self._choose_listed(text, nearby, self._better_names(self._lists[index]))
        chosen = self._choose_unlisted(chosen).replace(_CHOSEN_SLASH, "/")
        return chosen if chosen.strip() else text

    def _rank(self, script: str) -> int:
        """How well the rider reads a script: 0 their own, 1 Latin, 2 any other."""

        if script in self._own:
            return 0
        return 1 if script == LATIN else 2

    def _name_rank(self, name: str) -> int | None:
        script = _name_script(name)
        return None if script is None else self._rank(script)

    def _better_names(self, lists: Sequence[Sequence[str]]) -> dict[str, str]:
        """For each name the rider reads worse, the best-read name of the same street."""

        better: dict[str, str] = {}
        for names in lists:
            ranked = [(name, self._name_rank(name)) for name in _single_names(names)]
            ranks = [rank for _, rank in ranked if rank is not None]
            if not ranks:
                continue
            best = min(ranks)
            first = next(name for name, rank in ranked if rank == best)
            for name, rank in ranked:
                if rank is not None and rank > best:
                    better.setdefault(name, first)
        return better

    # Names Valhalla lists

    def _choose_listed(self, text: str, names: Sequence[str], better: Mapping[str, str]) -> str:
        present = sorted({name for name in names if name in text}, key=len, reverse=True)
        if not present:
            return text
        # The longest name first: a name may be the start of another one, or
        # hold a "/" itself ("青洲大馬路 / 青洲新路").
        one = "(?:" + "|".join(re.escape(name) for name in present) + ")"
        pieces: list[str] = []
        end = 0
        for match in re.finditer(f"{one}(?:/{one})*", text):
            before = text[match.start() - 1] if match.start() else ""
            after = text[match.end()] if match.end() < len(text) else ""
            if before == "/" or after == "/":
                # Beside a name that is not listed: read as text below.
                continue
            chosen = self._choose_among(re.findall(one, match.group()), better, before, after)
            if chosen is not None:
                pieces += [text[end:match.start()], _CHOSEN_SLASH.join(chosen)]
                end = match.end()
        pieces.append(text[end:])
        return "".join(pieces)

    def _choose_among(
        self, names: list[str], better: Mapping[str, str], before: str, after: str,
    ) -> list[str] | None:
        """The names of one street to print; None when ``names`` are not whole names in the text."""

        candidates = list(dict.fromkeys(better.get(name, name) for name in _single_names(names)))
        ranks = [self._name_rank(name) for name in candidates]
        present = [rank for rank in ranks if rank is not None]
        best = min(present) if present else None
        kept = [name for name, rank in zip(candidates, ranks) if rank is None or rank == best]
        # A changed name at either end has to be a whole name in the text,
        # not the listed part of a longer one ("道頓堀" in "道頓堀橋南詰").
        if kept[0] != names[0] and not _ends_there(names[0], before):
            return None
        if kept[-1] != names[-1] and not _ends_there(names[-1], after):
            return None
        return kept

    # Names Valhalla does not list

    def _choose_unlisted(self, text: str) -> str:
        position = text.find("/")
        while position != -1:
            shorter = self._without_name_beside(text, position)
            if shorter is None:
                position = text.find("/", position + 1)
            else:
                text = shorter
                position = text.find("/")
        return text

    def _without_name_beside(self, text: str, slash: int) -> str | None:
        """``text`` without the "/" at ``slash`` and the unreadable name on one side of it, or None."""

        for step in (-1, 1):
            script = self._first_script(text, slash, step, across_spaces=True)
            if script is None or script in self._wording:
                continue
            beside = self._first_script(text, slash, -step, across_spaces=False)
            if beside is None or self._rank(beside) >= self._rank(script):
                continue
            if _name_script(_word_beside(text, slash, -step)) is None:
                # A road number never costs a name its place.
                continue
            stop = slash + step
            while 0 <= stop < len(text):
                inside = _script(text[stop])
                if inside is not None:
                    if inside in self._wording or self._rank(inside) <= self._rank(beside):
                        break
                elif not _inside_a_name(text[stop]):
                    break
                stop += step
            if step == 1:
                run = text[slash + 1: stop]
                name = run.rstrip()
                if name.endswith((".", ",")) and (name != run or stop >= len(text)):
                    # The sentence's own full stop or comma.
                    name = name[:-1].rstrip()
                elif not self._name_ends_at(text, stop, step, spaced=name != run):
                    continue
                if name.strip():
                    rest = text[slash + 1 + len(name):]
                    # No space is left before the next "/" or where this one was.
                    return text[:slash].rstrip() + (rest.lstrip() if rest.lstrip().startswith("/") else rest)
            else:
                run = text[stop + 1: slash]
                name = run.lstrip()
                if name.strip() and self._name_ends_at(text, stop, step, spaced=name != run):
                    return text[: slash - len(name)] + text[slash + 1:].lstrip()
        return None

    def _first_script(self, text: str, slash: int, step: int, *, across_spaces: bool) -> str | None:
        """The script of the first letter on one side of a "/", or None when no name starts there.

        Without ``across_spaces`` the letter has to be in the word next to
        the "/": "405. Continue" has a road number there, not a name.
        """

        index = slash + step
        while 0 <= index < len(text) and text[index].isspace():
            index += step
        while 0 <= index < len(text):
            character = text[index]
            script = _script(character)
            if script is not None:
                return script
            if not _inside_a_name(character) or (character.isspace() and not across_spaces):
                return None
            index += step
        return None

    def _name_ends_at(self, text: str, stop: int, step: int, *, spaced: bool) -> bool:
        """Whether the run that stopped before ``text[stop]`` is a whole name."""

        if not 0 <= stop < len(text):
            return True
        script = _script(text[stop])
        if script is None:
            return True
        if not spaced:
            # Joined to the wording without a space: only where wording does that.
            return script in _UNSPACED_SCRIPTS
        # After a space: a word of the wording ("onto"), not the Latin part
        # of a name in two scripts ("91b شارع").
        return _word_beside(text, stop - step, step).isalpha()


def _word_beside(text: str, index: int, step: int) -> str:
    """The word next to ``text[index]`` on one side, without the punctuation around it."""

    start = index + step
    while 0 <= start < len(text) and text[start].isspace():
        start += step
    end = start
    while 0 <= end < len(text) and not text[end].isspace() and text[end] not in ("/", _CHOSEN_SLASH):
        end += step
    word = text[start:end] if step == 1 else text[end + 1: start + 1]
    return word.strip(".,;:!?")


def _inside_a_name(character: str) -> bool:
    """Whether a name can hold this character. A "/" ends a name, so it never does."""

    return (
        character.isdigit()
        or character.isalpha()
        or character in _INSIDE_A_NAME
        or unicodedata.category(character).startswith("M")
    )


def _ends_there(name: str, outside: str) -> bool:
    """Whether ``name`` ends at the character ``outside`` it and does not run on into it."""

    if not outside or not outside.isalnum():
        return True
    script = _script(outside)
    return script is not None and script not in {_script(character) for character in name}
