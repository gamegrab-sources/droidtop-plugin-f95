"""The F95zone source for droidtop: a python-kind plugin on contract 3 (droidtop docs/plugin-api.md 1.3, 1.10 and
3 A2, A3, A6).

It draws nothing. droidtop calls `handle(call_json)` and the job and event entry points at the end of this file, JSON
in and JSON out, and every row, sheet and search result is droidtop's own UI, drawn from the facets this plugin
returns. The only page a person sees that is not droidtop's is F95zone's own, in droidtop's web view, for sign-in and
downloads.

It runs contained (docs/plugin-api.md 5.3): no sockets and no files of its own. The network goes through droidtop's
`net.request` and `web.session`, and state through droidtop's data API.

This is the Python port of the plugin's former Dart code (a `flutter_embed` bundle up to 0.8.54,
mytop-project/tracker#1025). The behaviour, the facets it returns and the files it keeps (`state.json`,
`context.json`) are the same, so an installed copy keeps its watch list.

Standard library only, plus the gamegrab-sources shared module for the host call.
"""
import base64
import json
import math
import random
import re
import threading
import time
from urllib.parse import quote_plus, urlencode, urljoin, urlsplit

import gamegrab as gg  # embedded by build.sh

HostError = gg.HostError

# ================================================================ small helpers (Dart's parsing rules)

_INT = re.compile(r"[+-]?[0-9]+", re.A)


def _dstr(value):
    """A value as Dart's `toString()` writes it; None stays None."""
    if value is None:
        return None
    if value is True:
        return "true"
    if value is False:
        return "false"
    return str(value)


def _try_int(text):
    """Dart's `int.tryParse`: decimal digits with an optional sign, surrounding whitespace allowed."""
    if text is None:
        return None
    text = text.strip()
    return int(text) if _INT.fullmatch(text) else None


def _try_float(text):
    if text is None:
        return None
    text = text.strip()
    if not text or text.lower() in ("nan", "inf", "-inf", "+inf", "infinity", "-infinity", "+infinity"):
        return None if text.lower() != "nan" else float("nan")
    try:
        return float(text)
    except ValueError:
        return None


def _is_int(value):
    return isinstance(value, int) and not isinstance(value, bool)


def _is_num(value):
    return isinstance(value, (int, float)) and not isinstance(value, bool)


def _u16len(text):
    """A string's length as Dart counts it (UTF-16 code units)."""
    return len(text.encode("utf-16-le")) // 2


def _json(value):
    """Dart's `jsonEncode`: compact, non-ASCII kept as it is."""
    return json.dumps(value, separators=(",", ":"), ensure_ascii=False)


def _opt_str(value):
    if value is None or isinstance(value, str):
        return value
    raise TypeError("expected a string")


def _num_to_int(value):
    if not _is_num(value):
        raise TypeError("expected a number")
    return int(value)


def _clamp(value, low, high):
    return low if value < low else high if value > high else value


def _now_ms():
    return int(time.time() * 1000)


# ================================================================ thread links (lib/src/thread.dart)

_THREAD_LINK = re.compile(
    r"""(?:^|[\s<(\["'])(?:(?:https?:)?//)?(?:www\.)?f95zone\.to/threads/(?:[^/?#\s]*\.)?(\d+)(?=$|[/?#\s>\])"',.])""",
    re.I | re.A,
)
_NUMBER = re.compile(r"\d+", re.A)


def parse_thread(text):
    """The thread id in `text`: a thread's link as a browser shows it, the short form, or the bare number."""
    trimmed = (text or "").strip()
    if _NUMBER.fullmatch(trimmed):
        digits = trimmed
    else:
        m = _THREAD_LINK.search(trimmed)
        digits = m.group(1) if m else None
    thread = int(digits) if digits is not None else None
    return thread if thread is not None and thread > 0 else None


def thread_url(thread):
    return "https://f95zone.to/threads/%d/" % thread


# ================================================================ the host (lib/src/host.dart)


class Reply:
    """A reply (droidtop docs/plugin-api.md 1.3): `{ok, data}` or `{ok: false, error: {code, message}}`."""

    @staticmethod
    def ok(data=None):
        return {"ok": True, "data": data if data is not None else {}}

    @staticmethod
    def error(code, message):
        return {"ok": False, "error": {"code": code, "message": message}}


class HttpAnswer:
    def __init__(self, status, url, body):
        self.status = status
        self.url = url
        self.body = body


class Services:
    """The host calls the plugin uses. `host(api, op, args, version)` answers the broker's reply envelope."""

    # data.read answers in base64 inside a JSON string, which crosses droidtop's broker as UTF-16: 48 KiB keeps a
    # reply near 128 KB.
    CHUNK = 48 * 1024

    def __init__(self, host):
        self.host = host

    def _data(self, api, op, args):
        reply = self.host(api, op, args, 1)
        if not isinstance(reply, dict) or reply.get("ok") is not True:
            error = (reply or {}).get("error") if isinstance(reply, dict) else None
            error = error if isinstance(error, dict) else {}
            code = _dstr(error.get("code")) or "FAILED"
            message = _dstr(error.get("message")) or "%s %s failed" % (api, op)
            raise HostError(code, message)
        data = reply.get("data")
        return data if isinstance(data, dict) else {}

    def parse_thread_downloads(self, post):
        """droidtop's shared parser, when the complete starter post fits the broker call: (entries, message)."""
        if not post or _u16len(post) > 48 * 1024:
            return None, None
        try:
            reply = self._data("sources", "parse_thread", {"html": post})
        except HostError:
            return None, None
        entries = reply.get("entries")
        if isinstance(entries, list) and entries and all(isinstance(e, dict) for e in entries):
            return entries, None
        message = reply.get("message")
        return None, (message.strip() if isinstance(message, str) and message.strip() else None)

    def http(self, url, method="GET", headers=None, body=None, session=False, timeout_ms=30000):
        """One request; `session` sends it with the person's F95zone session (`web.session fetch`)."""
        args = {"url": url, "method": method}
        if headers is not None:
            args["headers"] = headers
        if body is not None:
            args["body"] = body
        args["as"] = "text"
        args["timeoutMs"] = timeout_ms
        data = self._data("web.session" if session else "net", "fetch" if session else "request", args)
        status = data.get("status")
        return HttpAnswer(
            int(status) if _is_num(status) else 0,
            _dstr(data.get("url")) if data.get("url") is not None else url,
            _dstr(data.get("body")) if data.get("body") is not None else "",
        )

    def context_open(self, context, fields, presence="both"):
        self._data("context", "open", {"context": context, "fields": fields, "presence": presence})

    def context_publish(self, context, records):
        return self._data("context", "publish", {"context": context, "records": records})

    def context_copy(self, context):
        return self._data("context", "copy", {"context": context})

    def read_json(self, name, preserve_on_error=False):
        """The plugin's own file `name` as JSON, or None when there is none."""
        got = bytearray()
        expected = None
        try:
            while True:
                data = self._data("data", "read", {"name": name, "offset": len(got), "length": self.CHUNK, "as": "base64"})
                raw = data.get("base64")
                chunk = base64.b64decode(_dstr(raw) if raw is not None else "", validate=True)
                eof = data.get("eof") is True
                if preserve_on_error:
                    size = data.get("size")
                    end = len(got) + len(chunk)
                    if not _is_int(size) or (expected is not None and size != expected) or end > size or eof != (end == size):
                        raise ValueError("Inconsistent data size")
                    expected = size
                got.extend(chunk)
                if eof:
                    break
                if not chunk:
                    raise ValueError("Incomplete data")
            if not got and not preserve_on_error:
                return None
            value = json.loads(bytes(got).decode("utf-8"))
            if value is None and preserve_on_error:
                raise ValueError("Missing data")
            return value
        except HostError as error:
            if preserve_on_error and (error.code != "NOT_FOUND" or got):
                raise
            return None
        except ValueError:
            if preserve_on_error:
                raise HostError("FAILED", "Saved watch data could not be read. Try again later.")
            return None

    def write_json(self, name, value, atomic=False):
        """Writes `value` as JSON to the plugin's own file `name`, in chunks the data API takes."""
        destination = "%s.%d.pending" % (name, random.SystemRandom().randrange(1 << 32)) if atomic else name
        payload = _json(value).encode("utf-8")
        try:
            offset = 0
            while offset < len(payload):
                end = min(offset + self.CHUNK, len(payload))
                written = self._data("data", "write", {
                    "name": destination,
                    "base64": base64.b64encode(payload[offset:end]).decode("ascii"),
                    "append": offset != 0,
                })
                if atomic and written.get("size") != end:
                    raise HostError("FAILED", "Droidtop did not confirm the full data write.")
                offset = end
            if atomic:
                result = self._data("data", "move", {"from": destination, "to": name})
                if result.get("moved") is not True:
                    raise HostError("FAILED", "Could not save the plugin data. The previous copy was kept.")
        except HostError:
            if atomic:
                try:
                    self._data("data", "delete", {"name": destination})
                except HostError:
                    pass  # Cleanup is best effort; the destination has not changed.
            raise

    def notify(self, title, text):
        try:
            self._data("notify", "post", {"title": title, "text": text})
        except HostError:
            pass  # A notification the person turned off, or the hourly limit: the update is still on the game's page.

    def signed_in(self):
        return self._data("web.session", "get_status", {}).get("signedIn") is True

    def sign_in(self, url, done_cookie=None):
        args = {"url": url}
        if done_cookie is not None:
            args["doneCookie"] = done_cookie
        return self._data("web.session", "sign_in", args).get("signedIn") is True

    def sign_out(self):
        self._data("web.session", "clear", {})

    def set_account(self, name):
        """Tells droidtop the signed-in account's name, for its account row. An older droidtop has no such op."""
        try:
            self._data("web.session", "set_account", {"name": name})
        except HostError:
            pass

    def set_setting_text(self, id, value=None, sub=None):
        """Pushes the text a declared settings row shows (`settings.set_text`, docs/plugin-api.md 1.10)."""
        args = {"id": id}
        if value is not None:
            args["value"] = value
        if sub is not None:
            args["sub"] = sub
        try:
            self._data("settings", "set_text", args)
        except HostError:
            pass

    def open_in_session(self, url, max=1):
        """Opens `url` with the account session; the host's captured files in order, and whether the link expired."""
        args = {"url": url}
        if max > 1:
            args["max"] = max
        data = self._data("web.session", "open_in_session", args)
        expired = data.get("expired") is True
        if data.get("captured") is not True:
            return [], expired
        files = data.get("downloads")
        if files is None:
            files = [data.get("download")]
        if not isinstance(files, list) or not files or len(files) > max or not all(_is_captured(f) for f in files):
            raise HostError("FAILED", "Droidtop returned an incomplete download selection. Open the page and select the files again.")
        return files, expired


def _is_captured(item):
    if not isinstance(item, dict):
        return False
    url, file_name, session = item.get("url"), item.get("fileName"), item.get("session")
    return (isinstance(url, str) and url != "" and isinstance(file_name, str) and file_name.strip() != ""
            and isinstance(session, str) and session.strip() != "")


# ================================================================ F95zone and F95Checker's index (lib/src/f95.dart)


def _blank_to_none(value):
    return None if value is None or value.strip() == "" else value.strip()


def _https_or_none(value):
    return value if value is not None and value.startswith("https://") else None


def version_or_none(value):
    """A version as a thread writes it, or None for none (blank, F95Checker's `N/A`)."""
    v = _blank_to_none(value)
    return None if v is None or v.upper() == "N/A" else v


def decode_list(value):
    """The index stores some lists as JSON text inside the JSON."""
    if isinstance(value, list):
        return value
    if isinstance(value, str) and value:
        try:
            decoded = json.loads(value)
        except ValueError:
            return []
        return decoded if isinstance(decoded, list) else []
    return []


class ThreadSummary:
    """One thread as F95zone's Latest Updates feed lists it."""

    def __init__(self, id, title, creator, version=None, cover=None):
        self.id = id
        self.title = title
        self.creator = creator
        self.version = version
        self.cover = cover

    @staticmethod
    def from_feed(item):
        raw = item.get("thread_id")
        id = raw if _is_int(raw) else _try_int(_dstr(raw) or "")
        if id is None or id <= 0:
            return None
        return ThreadSummary(
            id=id,
            title=_dstr(item.get("title")) or "" if item.get("title") is not None else "",
            creator=_dstr(item.get("creator")) if item.get("creator") is not None else "",
            version=_blank_to_none(_dstr(item.get("version"))),
            cover=_https_or_none(_dstr(item.get("cover"))),
        )


class Mirror:
    """A download mirror as F95Checker's index gives it: a label and an XPath selector for the link on the thread
    page (`//a[starts-with(@href,'...')][n]`)."""

    def __init__(self, section, label, selector, has_section_heading=True, group_index=None):
        self.section = section
        self.label = label
        self.selector = selector
        self.has_section_heading = has_section_heading
        self.group_index = group_index


# F95Checker's own `Type` enum (common/structs.py), the engine or kind of a thread.
ENGINES = {
    2: "ADRIFT", 4: "Flash", 31: "Godot", 5: "HTML", 6: "Java", 9: "Others", 10: "QSP", 11: "RAGS", 14: "Ren'Py",
    13: "RPG Maker", 16: "TADS", 19: "Unity", 20: "Unreal Engine", 21: "WebGL", 22: "Wolf RPG", 25: "GIF",
    29: "Video", 30: "CG", 24: "Comics", 26: "Manga", 27: "Pinup", 3: "Cheat Mod", 8: "Mod", 12: "README",
    15: "Request", 17: "Tool", 18: "Tutorial", 1: "Misc",
}

# droidtop's engines-database ids for the F95Checker types that name one engine; the acquire reply's engine hint.
# RPGM is left out on purpose: it is several engines, which droidtop tells apart from the files.
ENGINE_IDS = {14: "renpy", 5: "html", 31: "godot", 19: "unity", 20: "unreal"}

STATUSES = {"1": "In development", "2": "Completed", "3": "On hold", "4": "Abandoned"}

# F95Checker's own `Tag` enum (common/structs.py): the index answers a thread's tags by these numbers.
TAG_NAMES = {
    1: "2d game", 2: "2dcg", 3: "3d game", 4: "3dcg", 5: "adventure", 6: "ahegao", 140: "ai cg", 7: "anal sex",
    8: "animated", 9: "asset-addon", 10: "asset-ai-shoujo", 11: "asset-animal", 12: "asset-animation",
    13: "asset-audio", 14: "asset-bundle", 15: "asset-character", 16: "asset-clothing", 151: "asset-daz-gen1",
    141: "asset-daz-gen2", 142: "asset-daz-gen3", 143: "asset-daz-gen8", 144: "asset-daz-gen81",
    145: "asset-daz-gen9", 152: "asset-daz-m4", 153: "asset-daz-v4", 17: "asset-environment",
    18: "asset-expression", 146: "asset-female", 19: "asset-hair", 20: "asset-hdri", 21: "asset-honey-select",
    22: "asset-honey-select2", 23: "asset-koikatu", 24: "asset-light", 147: "asset-male", 25: "asset-morph",
    148: "asset-nonbinary", 150: "asset-playhome", 26: "asset-plugin", 27: "asset-pose", 28: "asset-prop",
    149: "asset-scene", 29: "asset-script", 30: "asset-shader", 31: "asset-texture", 32: "asset-utility",
    33: "asset-vehicle", 34: "bdsm", 35: "bestiality", 36: "big ass", 37: "big tits", 38: "blackmail",
    39: "bukkake", 40: "censored", 41: "character creation", 42: "cheating", 43: "combat", 44: "corruption",
    45: "cosplay", 46: "creampie", 47: "dating sim", 48: "dilf", 49: "drugs", 50: "dystopian setting",
    51: "exhibitionism", 52: "fantasy", 54: "female protagonist", 53: "female domination", 55: "footjob",
    56: "furry", 57: "futa/trans", 58: "futa/trans protagonist", 59: "gay", 60: "graphic violence", 61: "groping",
    62: "group sex", 63: "handjob", 64: "harem", 65: "horror", 66: "humiliation", 67: "humor", 68: "incest",
    69: "internal view", 70: "interracial", 71: "japanese game", 72: "kinetic novel", 73: "lactation",
    74: "lesbian", 75: "loli", 77: "male protagonist", 76: "male domination", 78: "management", 79: "masturbation",
    80: "milf", 81: "mind control", 82: "mobile game", 83: "monster", 84: "monster girl", 85: "multiple endings",
    86: "multiple penetration", 87: "multiple protagonist", 88: "necrophilia", 89: "no sexual content",
    90: "netorare", 91: "oral sex", 92: "paranormal", 93: "parody", 94: "platformer", 95: "point & click",
    96: "possession", 97: "pov", 98: "pregnancy", 99: "prostitution", 100: "puzzle", 101: "rape",
    102: "real porn", 103: "religion", 104: "romance", 105: "rpg", 106: "sandbox", 107: "scat",
    108: "school setting", 109: "sci-fi", 110: "sex toys", 111: "sexual harassment", 112: "shooter", 113: "shota",
    114: "side-scroller", 115: "simulator", 116: "sissification", 117: "slave", 118: "sleep sex", 119: "spanking",
    120: "strategy", 121: "stripping", 122: "superpowers", 123: "swinging", 124: "teasing", 125: "tentacles",
    126: "text based", 127: "titfuck", 128: "trainer", 129: "transformation", 130: "trap",
    131: "turn based combat", 132: "twins", 133: "urination", 134: "vaginal sex", 135: "virgin",
    136: "virtual reality", 137: "voiced", 138: "vore", 139: "voyeurism",
}


class ThreadDetail:
    """What F95Checker's index says about one thread (api.f95checker.dev/full)."""

    def __init__(self, id, name, version=None, developer=None, engine=None, status=None, description=None,
                 changelog=None, score=None, image=None, mirrors=(), last_updated=None, engine_id=None, tags=(),
                 votes=None):
        self.id = id
        self.name = name
        self.version = version
        self.developer = developer
        self.engine = engine
        self.status = status
        self.description = description
        self.changelog = changelog
        self.score = score
        self.image = image
        self.mirrors = list(mirrors)
        self.last_updated = last_updated
        self.engine_id = engine_id
        self.tags = list(tags)
        self.votes = votes

    @property
    def display_name(self):
        return self.name if self.name is not None else "F95zone thread %d (name unavailable)" % self.id

    @property
    def url(self):
        return thread_url(self.id)

    @staticmethod
    def parse(id, root):
        mirrors = []
        groups = decode_list(root.get("downloads"))
        for group_index, section in enumerate(groups):
            if not isinstance(section, list) or not section:
                continue
            heading = _blank_to_none(_dstr(section[0]))
            name = heading if heading is not None else "Downloads"
            links = section[1] if len(section) > 1 and isinstance(section[1], list) else []
            for link in links:
                if isinstance(link, list) and len(link) >= 2:
                    mirrors.append(Mirror(
                        name,
                        _dstr(link[0]) if link[0] is not None else "Download",
                        _dstr(link[1]) if link[1] is not None else "",
                        has_section_heading=heading is not None,
                        group_index=group_index,
                    ))
        type_ = _try_int(_dstr(root.get("type")) or "")
        return ThreadDetail(
            id=id,
            name=_blank_to_none(_dstr(root.get("name"))),
            version=version_or_none(_dstr(root.get("version"))),
            developer=_blank_to_none(_dstr(root.get("developer"))),
            engine=None if type_ is None else ENGINES.get(type_),
            status=STATUSES.get(_dstr(root.get("status"))),
            description=_blank_to_none(_dstr(root.get("description"))),
            changelog=_blank_to_none(_dstr(root.get("changelog"))),
            score=_try_float(_dstr(root.get("score")) or ""),
            image=_https_or_none(_dstr(root.get("image_url"))),
            mirrors=mirrors,
            last_updated=_try_int(_dstr(root.get("last_updated")) or ""),
            engine_id=None if type_ is None else ENGINE_IDS.get(type_),
            tags=[TAG_NAMES[t] for t in (_try_int(_dstr(tag) or "") for tag in decode_list(root.get("tags"))) if t in TAG_NAMES],
            votes=_try_int(_dstr(root.get("votes")) or ""),
        )


def http_error(site, status):
    """A site's HTTP failure in plain words, for the line droidtop shows under the source."""
    if status in (401, 403):
        return "%s refused the request. Try again later." % site
    if status in (404, 410):
        return "%s no longer has that page." % site
    if status == 429:
        return "%s asks to slow down. Try again in a minute." % site
    if status >= 500 or status == 0:
        return "%s is not answering right now. Try again later." % site
    return "%s sent an error (%d). Try again later." % (site, status)


_STOP_WORDS = {
    "a", "is", "the", "an", "and", "are", "as", "at", "be", "but", "by", "for", "if", "in", "into", "it", "no", "not",
    "of", "on", "or", "such", "that", "their", "then", "there", "these", "they", "this", "to", "was", "will", "with",
}


def sanitize_query(text):
    """A search the Latest Updates feed accepts: F95Checker's own cut (30 characters, punctuation and stop words out)."""
    normalized = re.sub(r"[’']s\s+", " ", text, flags=re.I)
    normalized = re.sub(r"[?&/':;.\-+!~(),*\[\]_]+", " ", normalized)
    normalized = re.sub(r"\s+", " ", normalized).strip()
    words = [w for w in normalized.split(" ") if w and w.lower() not in _STOP_WORDS]
    result = ""
    for word in words:
        addition = ("" if not result else " ") + word
        remaining = 30 - len(result)
        if remaining <= 0:
            break
        result += addition[:max(0, min(len(addition), remaining))]
        if len(addition) > remaining:
            break
    return result


def name_key(name):
    """Two names are the same game when they are equal less case and punctuation (droidtop's `GameNaming.nameKey`)."""
    return re.sub(r"[^a-z0-9]+", "", name.lower())


_FOLDER_PLATFORM = re.compile(r"[-_ .](pc|win|windows|linux|mac|osx|android|market)$", re.I)
_FOLDER_VERSION = re.compile(r"[-_ .]+((v|ver|version|ep|episode|ch|chapter)[ ._-]?\d+([._]\d+)*|\d+([._]\d+)+)[a-z]?$", re.I | re.A)


def folder_title(folder):
    """A game folder's name without what a release adds to it: a version and a platform."""
    name = folder.strip()
    for _ in range(4):
        before = name
        name = _FOLDER_VERSION.sub("", _FOLDER_PLATFORM.sub("", name, count=1), count=1).strip()
        if name == before:
            break
    return re.sub(r"[_.]+", " ", name).strip()


# ---------------------------------------------------------------- mirrors on a thread page

# Keep the picker and thread matcher on the same platform vocabulary.
_PLATFORM_ALIASES = {
    "windows": r"win(?:dows)?(?:32|64)?|pc",
    "linux": r"linux(?:32|64)?",
    "mac": r"mac(?:\s*os(?:\s*x)?)?|os\s*x|apple",
    "android": r"android|apk",
}
_PLATFORM_HEADING_SEPARATOR = re.compile(r"\s*,\s*and\s+|\s*[/+&|,]\s*|\s+and\s+", re.I)
_PLATFORM_WORDS = {p: re.compile(r"\b(?:" + a + r")\b", re.I) for p, a in _PLATFORM_ALIASES.items()}
_COMPLETE_PLATFORM = {p: re.compile(r"(?:" + a + r")", re.I) for p, a in _PLATFORM_ALIASES.items()}


def systems_of(heading):
    """Platforms named by a download heading, in droidtop's display order."""
    spaced = re.sub(r"[/_\-&,+|]", " ", heading)
    return [p for p, word in _PLATFORM_WORDS.items() if word.search(spaced)]


def _platform_heading_key(name):
    platforms = set()
    for part in _PLATFORM_HEADING_SEPARATOR.split(name):
        match = next((p for p, rx in _COMPLETE_PLATFORM.items() if rx.fullmatch(part.strip())), None)
        if match is None:
            return None
        platforms.add(match)
    return "/".join(sorted(platforms))


_STARTER_MARK = re.compile(r"""<[a-z]+\b[^>]*\bclass\s*=\s*["'][^"']*\bmessage-threadStarterPost\b""", re.I)
_NEXT_POST = re.compile(r"""<article\b[^>]*\bclass\s*=\s*["'](?:[^"']*\s)?message["'\s]""", re.I)


def starter_post(html):
    """The thread's first post in `html` (XenForo marks it `message-threadStarterPost`), up to the next post; the
    whole page when it has no such mark."""
    mark = _STARTER_MARK.search(html)
    if mark is None:
        return html
    nxt = _NEXT_POST.search(html, mark.end())
    return html[mark.start():nxt.start() if nxt else len(html)]


# Consume each complete anchor so its label cannot act as a section heading.
_ANCHOR_PATTERN = r"""<a(?=\s|>)((?:[^<>"']|"[^"]*"|'[^']*')*)>(.*?)</a\s*>"""
_ANCHORS = re.compile(_ANCHOR_PATTERN, re.I | re.S)
_HEADING_TOKENS = re.compile(_ANCHOR_PATTERN + r"|<[^>]*>|[^<]+", re.I | re.S)
_LINK_ATTRIBUTE = re.compile(r"""\"[^\"]*\"|'[^']*'|\shref\s*=\s*(?:"([^"]+)"|'([^']+)'|([^\s"'=<>`]+)(?=\s|\Z))""", re.I)
_SELECTOR = re.compile(r"""//a\[starts-with\(@href,\s*['"]([^'"]+)['"]\)\](?:\[(\d+)\])?""", re.A)


def _link_address(attributes):
    for m in _LINK_ATTRIBUTE.finditer(attributes):
        address = m.group(1) or m.group(2) or m.group(3)
        if address is not None:
            return address
    return None


def _unescape(s):
    return s.replace("&amp;", "&").replace("&quot;", '"').replace("&#039;", "'")


def _text(inner):
    return re.sub(r"\s+", " ", _unescape(re.sub(r"<[^>]*>", " ", inner))).strip()


def _key(s):
    """A label as a key: letters and digits only, lower case."""
    return re.sub(r"[^a-z0-9]", "", s.lower())


class MirrorResolver:
    """Reads the starter post once when resolving several mirrors from one page."""

    def __init__(self, html):
        self._post = starter_post(html)
        self._links = []
        for anchor in _ANCHORS.finditer(self._post):
            url = _link_address(anchor.group(1))
            if url is not None:
                self._links.append((_unescape(url), _text(anchor.group(2)), anchor.start()))
        self._runs = []
        for token in _HEADING_TOKENS.finditer(self._post):
            if token.group(0).startswith("<"):
                continue
            text = _unescape(token.group(0)).strip().lower()
            colon = text.find(":")
            heading = text if colon < 0 else text[:colon].rstrip()
            self._runs.append((token.start(), text, _platform_heading_key(heading)))

    def resolve(self, selector, label="", section="", other_sections=()):
        given = selector.strip()
        if given.startswith("https://f95zone.to/"):
            return given
        m = _SELECTOR.fullmatch(given)
        if m is None:
            return None
        prefix = m.group(1)
        index = _try_int(m.group(2) or "1")
        if index is None or index < 1:
            return None
        links = [link for link in self._links if link[0].startswith(prefix)]
        if not links:
            return None
        nth = links[index - 1] if index <= len(links) else None
        wanted = _key(label)
        section_text = section.strip().lower()
        current_platform = _platform_heading_key(section_text)
        heading_names = {section_text} | {n.strip().lower() for n in other_sections}
        heading_names.discard("")
        boundaries = [
            run for run in self._runs
            if run[2] is not None or any(run[1] == n or run[1].startswith(n + ":") for n in heading_names)
        ]
        ranges = []
        if not section_text:
            ranges.append((-1, len(self._post)))
        else:
            for i, run in enumerate(boundaries):
                if run[1] == section_text or run[1].startswith(section_text + ":") or (
                        current_platform is not None and run[2] == current_platform):
                    ranges.append((run[0], boundaries[i + 1][0] if i + 1 < len(boundaries) else len(self._post)))
        candidates = [
            link for link in links
            if any(lo < link[2] < hi for lo, hi in ranges) and (not wanted or _key(link[1]) == wanted)
        ]
        if nth is not None and nth in candidates:
            return nth[0]
        return candidates[0][0] if len(candidates) == 1 else None


def resolve_mirror(html, selector, label="", section="", other_sections=()):
    """The link a mirror selector picks out of a thread page (F95Checker's `//a[starts-with(@href,'PREFIX')][N]`,
    counted in the first post), settled by the mirror's label and heading when N is stale (Droidtop/tracker#862).
    A mirror given as an F95zone address (a masked link) is its own link (Droidtop/tracker#650)."""
    return MirrorResolver(html).resolve(selector, label=label, section=section, other_sections=other_sections)


def guest_page(html):
    """Whether `html` is a thread page F95zone served to a guest (XenForo marks its `<html>` logged out)."""
    return re.search(r"""<html\b[^>]*\bdata-logged-in\s*=\s*["']false["']""", html, re.I) is not None


def parse_fast_check(body, asked):
    """A fast check's answer: thread -> last-changed stamp; None when the index refused the batch."""
    try:
        parsed = json.loads(body)
    except ValueError:
        raise HostError("FAILED", index_not_data(body))
    if not isinstance(parsed, dict):
        return None
    if _dstr(parsed.get("INDEX_ERROR")) or "":
        raise HostError("FAILED", "F95Checker's index could not answer. Try again later.")
    out = {}
    for id in asked:
        stamp = _try_int(_dstr(parsed.get(str(id))) or "")
        if stamp is not None and stamp > 0:
            out[id] = stamp
    return out


def index_down(body):
    """The index's own downtime pages come back as HTML with a 200."""
    return "502: Bad gateway" in body or "521: Web server is down" in body


def check_page(html):
    """Whether `html` is a browser check (Cloudflare's "Just a moment" page) rather than the page or data asked for."""
    lower = html.lower()
    return "just a moment" in lower or "challenge-platform" in lower or "cf-chl" in lower or "checking your browser" in lower


def index_not_data(body):
    """Why the index's answer is not data, in one plain sentence (Droidtop/tracker#837)."""
    if not body.strip():
        return "F95Checker's index sent nothing back."
    if check_page(body):
        return "F95Checker's index answered with a browser check instead of data."
    return "F95Checker's index answered with a web page instead of data."


_TITLE_PREFIXES = {
    "vn", "ren'py", "rpgm", "unity", "html", "others", "completed", "onhold", "abandoned", "unreal engine", "flash",
    "qsp", "rags", "java", "tads", "webgl", "wolf rpg", "adrift", "collection", "mod", "cheat mod", "tool", "godot",
    "ren'py mod", "twine", "siterip", "manga", "comics", "cg", "animation", "pinup", "gif", "video", "ai cg", "renpy",
}
_VERSION_BRACKET = re.compile(r"(v\s*\d|\d|ep(isode)?\.?\s*\d|ch(apter)?\.?\s*\d|final|season\s*\d)", re.I)


def parse_thread_title(html):
    """A thread page's name and version from its `<title>` ("Name [v0.5.1] [Developer] | F95zone"), or None."""
    m = re.search(r"<title[^>]*>([^<]*)</title>", html, re.I)
    if m is None:
        return None
    title = re.sub(r"\s*\|\s*F95zone\s*$", "", _unescape(m.group(1)), count=1, flags=re.I).strip()
    brackets = [b.strip() for b in re.findall(r"\[([^\]]*)\]", title)]
    first = title.find("[")
    name = (title if first < 0 else title[:first]).strip()
    while True:
        dash = name.find(" - ")
        if dash < 0 or name[:dash].strip().lower() not in _TITLE_PREFIXES:
            break
        name = name[dash + 3:].strip()
    if not name or name.lower() == "f95zone":
        return None
    version = next((b for b in brackets if _VERSION_BRACKET.match(b)), "")
    return {"name": name, "version": version_or_none(version)}


def _index_json(body):
    try:
        return json.loads(body)
    except ValueError:
        raise HostError("FAILED", index_not_data(body))


class F95Client:
    """The client for F95zone's Latest Updates feed and F95Checker's public index, with the pacing F95Checker's own
    client uses: at most ten threads per fast check, a second between requests."""

    INDEX = "https://api.f95checker.dev"
    FAST_CHECK_MAX = 10
    SPACING_S = 1.0

    def __init__(self, services, pause=None):
        self.services = services
        self._pause = pause or time.sleep
        self._requests = 0

    def _spaced(self):
        if self._requests > 0:
            self._pause(self.SPACING_S)
        self._requests += 1

    def search(self, query, rows=30):
        clean = sanitize_query(query)
        if not clean:
            return []
        return self._feed({"search": clean, "sort": "likes"}, rows)

    def latest(self, rows=20):
        """The games F95zone's Latest Updates page lists first: the newest updates, as the site shows them."""
        return self._feed({"sort": "date"}, rows)

    def _feed(self, query, rows):
        params = {"cmd": "list", "cat": "games", "page": "1"}
        params.update(query)
        params["rows"] = str(rows)
        url = "https://f95zone.to/sam/latest_alpha/latest_data.php?" + urlencode(params, quote_via=quote_plus)
        self._spaced()
        answer = self.services.http(url)
        if answer.status != 200:
            raise HostError("FAILED", http_error("F95zone", answer.status))
        invalid = HostError("FAILED", "F95Zone returned an unreadable games list. Try again later.")
        try:
            root = json.loads(answer.body)
        except ValueError:
            raise invalid
        if not isinstance(root, dict):
            raise invalid
        if _dstr(root.get("status")) != "ok":
            raise HostError("FAILED", "F95zone refused the search. Try again later." if "search" in query
                            else "F95zone did not list its latest updates. Try again later.")
        message = root.get("msg")
        data = message.get("data") if isinstance(message, dict) else None
        if not isinstance(data, list):
            raise invalid
        threads = [t for t in (ThreadSummary.from_feed(i) for i in data if isinstance(i, dict)) if t is not None]
        if data and not threads:
            raise invalid
        return threads

    def fast_check(self, threads):
        """Last-changed stamps for `threads`; a refused batch is asked again one thread at a time."""
        stamps = {}
        for i in range(0, len(threads), self.FAST_CHECK_MAX):
            batch = threads[i:i + self.FAST_CHECK_MAX]
            answered = self._fast(batch)
            if answered is not None:
                stamps.update(answered)
            elif len(batch) > 1:
                for id in batch:
                    one = self._fast([id])
                    if one is not None:
                        stamps.update(one)
        return stamps

    def _fast(self, batch):
        self._spaced()
        answer = self.services.http("%s/fast?ids=%s" % (self.INDEX, ",".join(str(i) for i in batch)))
        if answer.status == 429:
            raise HostError("RATE_LIMITED", "The F95Zone update index asked to slow down.")
        if answer.status != 200 and check_page(answer.body):
            raise HostError("FAILED", index_not_data(answer.body))
        if answer.status >= 500 or index_down(answer.body):
            raise HostError("FAILED", "F95Checker's index is down.")
        if answer.status == 400:
            return None
        if answer.status != 200:
            raise HostError("FAILED", http_error("F95Checker's index", answer.status))
        return parse_fast_check(answer.body, batch)

    def from_page(self, id):
        """The thread read from F95zone itself, with the person's session, for when F95Checker's index cannot answer
        (Droidtop/tracker#837): its name and version from the page's title. None when F95zone says it is gone."""
        self._spaced()
        answer = self.services.http(thread_url(id), session=True)
        if answer.status == 429:
            raise HostError("RATE_LIMITED", "F95zone asked to slow down.")
        if check_page(answer.body):
            raise HostError("BROWSER_CHECK_REQUIRED", "F95zone showed a browser check.")
        if answer.status == 404:
            return None
        if answer.status == 401:
            raise HostError("SIGN_IN_REQUIRED", "Sign in to F95Zone to check this thread.")
        if answer.status >= 400:
            raise HostError("FAILED", http_error("F95zone", answer.status))
        read = parse_thread_title(answer.body)
        if read is None:
            if guest_page(answer.body):
                raise HostError("SIGN_IN_REQUIRED", "F95Zone showed this thread only to members. Sign in to check it.")
            raise HostError("FAILED", "F95zone's thread page has no title this plugin can read; its layout may have changed.")
        return read

    def full(self, id, stamp=0):
        """The thread's details, or None when the index says it is gone (400, 403, 404)."""
        root = self.full_json(id, stamp=stamp)
        return None if root is None else ThreadDetail.parse(id, root)

    def full_json(self, id, stamp=0):
        """The index's answer for the thread as it came, for a caller that keeps it; None when the thread is gone."""
        self._spaced()
        answer = self.services.http("%s/full/%d?ts=%d" % (self.INDEX, id, stamp))
        if answer.status == 429:
            raise HostError("RATE_LIMITED", "The F95Zone update index asked to slow down.")
        if answer.status != 200 and check_page(answer.body):
            raise HostError("FAILED", index_not_data(answer.body))
        if answer.status in (400, 403, 404):
            return None
        if answer.status >= 500 or index_down(answer.body):
            raise HostError("FAILED", "F95Checker's index is down.")
        if answer.status != 200:
            raise HostError("FAILED", http_error("F95Checker's index", answer.status))
        root = _index_json(answer.body)
        if not isinstance(root, dict):
            raise HostError("FAILED", index_not_data(answer.body))
        if _dstr(root.get("INDEX_ERROR")) or "":
            raise HostError("FAILED", "F95Checker's index could not answer. Try again later.")
        name = root.get("name")
        if not isinstance(name, str) or not name.strip():
            raise HostError("FAILED", "F95Checker's index returned incomplete thread details. Try again later.")
        return root


# ================================================================ what the plugin keeps (lib/src/state.dart)


class ThreadCheck:
    """Per linked thread, what F95Checker's index last said, and the newest version the person was told about."""

    def __init__(self, id, stamp=0, version=None, title=None, notified=None):
        self.id = id
        self.stamp = stamp
        self.version = version
        self.title = title
        self.notified = notified

    def to_json(self):
        return {"id": self.id, "stamp": self.stamp, "version": self.version, "title": self.title, "notified": self.notified}


class WatchedThread:
    """One watched thread in the plugin's context (F95Checker's `games` row: its `id` IS the thread id)."""

    def __init__(self, id, name, changed_at, version=None, installed=None, notes="", watched=True, finished=None,
                 field_at=None):
        self.id = id
        self.name = name
        self.version = version
        self.installed = installed
        self.notes = notes
        self.changed_at = changed_at
        self.watched = watched
        self.finished = finished
        self.field_at = dict(field_at or {})

    @property
    def watch_changed_at(self):
        return self.field_at.get("watched", self.changed_at)

    def to_json(self):
        return {
            "id": self.id,
            "name": self.name,
            "version": self.version,
            "installed": self.installed,
            "notes": self.notes,
            "changedAt": self.changed_at,
            "watched": self.watched,
            "finished": self.finished,
            "fieldAt": self.field_at,
        }

    @staticmethod
    def from_json(j):
        watched = j.get("watched")
        if watched is not None and not isinstance(watched, bool):
            raise TypeError("watched")
        field_at = j.get("fieldAt")
        if field_at is not None and not isinstance(field_at, dict):
            raise TypeError("fieldAt")
        changed = j.get("changedAt")
        name = _opt_str(j.get("name"))
        notes = _opt_str(j.get("notes"))
        return WatchedThread(
            id=_num_to_int(j.get("id")),
            name=name if name is not None else "",
            version=_opt_str(j.get("version")),
            installed=_opt_str(j.get("installed")),
            notes=notes if notes is not None else "",
            changed_at=0 if changed is None else _num_to_int(changed),
            watched=True if watched is None else watched,
            finished=_opt_str(j.get("finished")),
            field_at={_dstr(k): _num_to_int(v) for k, v in (field_at or {}).items()},
        )


class Context:
    """The person's F95 state that belongs to the plugin: watched threads with their installed and latest versions
    and notes. This is what context sync keeps the same as F95Checker's database (docs/CONTEXT.md)."""

    def __init__(self, watched=None, site_synced_at=0, copy_keys=None):
        self.watched = dict(watched or {})
        self.site_synced_at = site_synced_at
        self.copy_keys = set(copy_keys or ())

    @property
    def active(self):
        return [w for w in self.watched.values() if w.watched]

    def next_watch_timestamp(self, now):
        """Keep edits and site snapshots ordered when they share a clock tick or the clock moves back."""
        latest = self.site_synced_at
        for thread in self.watched.values():
            if thread.changed_at > latest:
                latest = thread.changed_at
        return now if now > latest else latest + 1

    def to_json(self):
        return {
            "format": 1,
            "siteSyncedAt": self.site_synced_at,
            "copyKeys": sorted(self.copy_keys),
            "watched": [w.to_json() for w in self.watched.values()],
        }

    @staticmethod
    def from_json(raw):
        if not isinstance(raw, dict):
            return Context()
        rows = raw.get("watched")
        if rows is None:
            rows = []
        if not isinstance(rows, list):
            raise TypeError("watched")
        watched = {}
        for item in rows:
            if isinstance(item, dict):
                watched[_num_to_int(item.get("id"))] = WatchedThread.from_json(item)
        synced = raw.get("siteSyncedAt")
        keys = raw.get("copyKeys")
        if keys is None:
            keys = []
        if not isinstance(keys, list):
            raise TypeError("copyKeys")
        return Context(
            watched=watched,
            site_synced_at=0 if synced is None else _num_to_int(synced),
            copy_keys={int(k) for k in keys if _is_num(k)},
        )

    def to_copy(self):
        """The watched threads as the context's copy for droidtop: one record per thread id, the declared fields."""
        return {
            str(w.id): {
                "name": w.name,
                "version": w.version or "",
                "installed": w.installed or "",
                "finished": w.finished or "",
                "notes": w.notes,
            }
            for w in self.active
        }

    def take_copy(self, records, now):
        """Brings in a merged copy droidtop received, at `now`. Returns whether anything changed."""
        changed = False

        def text(v):
            return v if isinstance(v, str) and v else None

        keys = set()
        for key, r in records.items():
            id = _try_int(key)
            if id is None or id <= 0 or not isinstance(r, dict):
                continue
            keys.add(id)
            w = self.watched.get(id)
            if w is None:
                w = self.watched[id] = WatchedThread(id=id, name="", changed_at=now)
                changed = True

            def update(field, differs, apply, w=w):
                nonlocal changed
                if not differs:
                    return
                # Older records used changedAt for the watch itself. Preserve it before editing metadata.
                w.field_at.setdefault("watched", w.changed_at)
                apply()
                w.field_at[field] = now
                w.changed_at = now
                changed = True

            name = text(r.get("name"))
            if name is not None:
                update("name", name != w.name, lambda w=w, name=name: setattr(w, "name", name))
            for field in ("version", "installed", "finished"):
                if field in r:
                    value = text(r.get(field))
                    update(field, value != getattr(w, field), lambda w=w, f=field, v=value: setattr(w, f, v))
            if "notes" in r:
                notes = r.get("notes") or ""
                update("notes", notes != w.notes, lambda w=w, n=notes: setattr(w, "notes", n))
            update("watched", not w.watched, lambda w=w: setattr(w, "watched", True))
        for id in self.copy_keys - keys:
            w = self.watched.get(id)
            if w is not None and w.watched:
                w.watched = False
                w.changed_at = now
                w.field_at["watched"] = now
                changed = True
        shared_set_changed = keys != self.copy_keys
        self.copy_keys = keys
        return changed or shared_set_changed

    def merge_site(self, site, now):
        """The watch list as F95zone shows it now (thread id -> title), taken in at `now`."""
        for id, title in site.items():
            known = self.watched.get(id)
            if known is None:
                self.watched[id] = WatchedThread(id=id, name=title, changed_at=now)
            elif not known.watched and known.watch_changed_at <= self.site_synced_at:
                known.watched = True
                known.changed_at = now
                known.field_at["watched"] = now
            if known is not None and not known.name:
                known.name = title
        for known in self.watched.values():
            if known.watched and known.id not in site and known.watch_changed_at <= self.site_synced_at:
                known.watched = False
                known.changed_at = now
                known.field_at["watched"] = now
        self.site_synced_at = now

    def needs_watch_sync(self, entry):
        """Whether this entry changed after the last complete read from F95zone."""
        return entry.watch_changed_at > self.site_synced_at

    def pending_for_site(self, site):
        """Changes made here since the last read that F95zone does not have yet: thread id -> watch or unwatch."""
        return {w.id: w.watched for w in self.watched.values() if self.needs_watch_sync(w) and w.watched != (w.id in site)}


class PluginState:
    def __init__(self, checks=None):
        self.checks = dict(checks or {})

    def to_json(self):
        return {"format": 1, "checks": [c.to_json() for c in self.checks.values()]}

    @staticmethod
    def from_json(raw):
        if raw is None:
            return PluginState()
        rows = raw.get("checks") if isinstance(raw, dict) else None
        if not isinstance(rows, list):
            raise ValueError("Missing update history")
        checks = {}
        for row in rows:
            if not isinstance(row, dict):
                raise ValueError("Invalid update entry")
            id, stamp = row.get("id"), row.get("stamp")
            if (not _is_int(id) or id <= 0 or id in checks or (stamp is not None and not _is_int(stamp))
                    or any(row.get(k) is not None and not isinstance(row.get(k), str) for k in ("version", "title", "notified"))):
                raise ValueError("Invalid update entry")
            checks[id] = ThreadCheck(id=id, stamp=stamp or 0, version=row.get("version"), title=row.get("title"),
                                     notified=row.get("notified"))
        return PluginState(checks)


# ================================================================ the plugin (lib/src/plugin.dart)

# The source key droidtop stores a person's thread links under. Never change it.
SOURCE_KEY = "f95zone"
LOGIN_URL = "https://f95zone.to/login/"
SIGNED_IN_COOKIE = "xf_user"
_STATE_FILE = "state.json"
_CONTEXT_FILE = "context.json"

# The context F95Checker's adapter serves on the person's computers (docs/CONTEXT.md; plugin-api.md 3 F8).
CONTEXT_ID = "f95checker"
CONTEXT_FIELDS = [
    {"name": "name", "direction": "to_device", "rule": "computer"},
    {"name": "url", "direction": "to_device", "rule": "computer"},
    {"name": "version", "direction": "to_device", "rule": "computer"},
    {"name": "installed", "direction": "both", "rule": "device"},
    {"name": "finished", "direction": "both", "rule": "device"},
    {"name": "notes", "direction": "both", "rule": "ask"},
]

UNREADABLE_PAGE = "F95zone sent a page this plugin could not read."
# The error codes droidtop draws in its own words (plugin-api.md 1.11, point 4), passed through as they are.
SHARED_CODES = {"PERMISSION_DENIED", "SIGN_IN_REQUIRED", "BROWSER_CHECK_REQUIRED", "RATE_LIMITED", "NOT_FOUND"}
SIGN_IN_FOR_LINKS = "Sign in to F95zone to get download links"
BROWSER_CHECK_FOR_DOWNLOADS = "Open the thread in Droidtop’s browser and complete the browser check before downloading."
RATE_LIMITED_FOR_DOWNLOADS = "F95Zone asked to slow down. Try downloading again later."
SETTINGS_TARGET = "settings.page"
FEATURED_PLATFORMS = {"", "pc", "windows", "linux"}
METADATA_STATUS = {"In development": "ongoing", "Completed": "completed", "On hold": "onhold", "Abandoned": "abandoned"}
# How long the scrape keeps what F95zone and F95Checker told it. Game pages and update checks always ask anew.
SCRAPE_CACHE_MS = 7 * 24 * 60 * 60 * 1000
# Droidtop drops record link tokens longer than this in its download contract.
_MAX_MIRROR_LINK = 2048


def _field(value, key):
    return value.get(key) if isinstance(value, dict) else None


def _thread_id(value):
    id = _try_int(_dstr(value) if value is not None else "null")
    return id if id is not None and id > 0 else None


def _signed_out_page(answer):
    """A guest marker on an error page does not prove the saved session has ended."""
    return answer.status == 401 or (answer.status == 200 and guest_page(answer.body))


def account_name(html):
    """The signed-in member's name from a XenForo page's navigation, or None."""
    m = re.search(r'class="p-navgroup-user-linkText"[^>]*>([^<]{1,64})<', html)
    raw = m.group(1).strip() if m else None
    if not raw:
        return None
    return raw.replace("&lt;", "<").replace("&gt;", ">").replace("&quot;", '"').replace("&#039;", "'").replace("&amp;", "&")


def csrf_token(html):
    """XenForo's CSRF token, which every form post carries (`data-csrf` on the page's root element)."""
    m = re.search(r"""data-csrf\s*=\s*["']([^"']+)["']""", html)
    return m.group(1) if m else None


_EMPTY_WATCH_LIST = re.compile(r">\s*You are not watching any threads[.]?\s*<", re.I)
_PRIMARY_WATCH_LINK = re.compile(r"""<a(?=\s)([^>]*\sdata-tp-primary\s*=\s*(?:"on"|'on')[^>]*)>(.*?)</a>""", re.I | re.S)
_HREF = re.compile(r"""\shref\s*=\s*(["'])(.*?)\1""", re.I)


def watched_threads(html):
    """The threads a watched-threads page lists: thread id -> title, from its primary thread links."""
    out = {}
    for m in _PRIMARY_WATCH_LINK.finditer(html):
        h = _HREF.search(m.group(1))
        href = h.group(2) if h else ""
        try:
            id = parse_thread(urljoin("https://f95zone.to/", href.strip()))
        except ValueError:
            id = None
        if id is None:
            raise HostError("FAILED", "F95zone sent a watch-list entry the plugin could not read. Try syncing again later.")
        name = re.sub(r"\s+", " ", re.sub(r"<[^>]+>", "", m.group(2)).replace("&amp;", "&")).strip()
        previous = out.get(id)
        if previous and name and previous != name:
            raise HostError("FAILED", "F95zone sent conflicting entries for one watched thread. Try syncing again later.")
        if not previous:
            out[id] = name
    return out


def _has_next_watch_page(html):
    for m in re.finditer(r"""<a(?=\s)[^>]*\sclass\s*=\s*(["'])(.*?)\1""", html, re.I | re.S):
        if "pageNav-jump--next" in re.split(r"\s+", m.group(2)):
            return True
    # A compact pager can expose the next page only as a link relation.
    for m in re.finditer(r"""<(?:a|link)(?=\s)[^>]*\srel\s*=\s*(["'])(.*?)\1""", html, re.I | re.S):
        if "next" in re.split(r"\s+", m.group(2).lower()):
            return True
    return False


def _view(title, items, subtitle=None):
    view = {"view": 1, "title": title}
    if subtitle is not None:
        view["subtitle"] = subtitle
    view["sections"] = [{"id": "main", "items": items}]
    return view


def mirror_link(index, mirror):
    """A download choice identifies its section, label and selector as well as its position."""
    return "%d:%s" % (index, _json([mirror.section, mirror.label, mirror.selector, mirror.has_section_heading]))


def _mirror_index(link):
    if _u16len(link) > _MAX_MIRROR_LINK:
        return None
    colon = link.find(":")
    if colon <= 0 or colon == len(link) - 1:
        return None
    index = _try_int(link[:colon])
    return index if index is not None and index >= 0 else None


def mirror_for(detail, link):
    """The mirror a record page's `link` names, if the thread still lists it at that place under that label."""
    index = _mirror_index(link)
    if index is None:
        return None
    current = None
    for slot, mirror in enumerate(detail.mirrors):
        # Older structured tokens used the display heading for unheaded groups.
        old_token = "%d:%s" % (index, _json([mirror.section, mirror.label, mirror.selector])) == link
        if mirror_link(index, mirror) != link and not old_token:
            continue
        if current is not None:
            return None
        current = slot
    if current is not None:
        return current
    # Older cached pages used just the slot and label: kept only if the label still names one mirror, unmoved.
    if index >= len(detail.mirrors):
        return None
    legacy = link[link.find(":") + 1:]
    if detail.mirrors[index].label != legacy:
        return None
    return index if sum(1 for m in detail.mirrors if m.label == legacy) == 1 else None


def _mirror_section_headings(detail):
    return {m.section for m in detail.mirrors if m.has_section_heading}


def _mirror_section_label(headings, mirror):
    if not mirror.has_section_heading and mirror.section in headings:
        return "Unlabeled downloads"
    return mirror.section


def _mirror_address(resolver, mirror, sections):
    address = resolver.resolve(mirror.selector, label=mirror.label,
                               section=mirror.section if mirror.has_section_heading else "", other_sections=sections)
    if address is None or _u16len(address) > 2048:
        return None
    try:
        parts = urlsplit(address)
        host = parts.hostname
    except ValueError:
        return None
    return address if parts.scheme == "https" and host and "@" not in parts.netloc else None


def mirror_addresses(detail, html):
    """Each mirror's https address on the thread page, by the mirror's place; one without a link is left out."""
    resolver = MirrorResolver(html)
    sections = _mirror_section_headings(detail)
    out = {}
    for i, mirror in enumerate(detail.mirrors):
        url = _mirror_address(resolver, mirror, sections)
        if url is not None:
            out[i] = url
    return out


def mirror_for_download(detail, html, index, skip_url=None):
    """The selected mirror, or another mirror in the same named download section: (mirror, url) or None."""
    selected = detail.mirrors[index]
    resolver = MirrorResolver(html)
    sections = _mirror_section_headings(detail)
    url = _mirror_address(resolver, selected, sections)
    if url is not None and url != skip_url:
        return selected, url
    if not selected.has_section_heading:
        return None
    for mirror in detail.mirrors:
        if (mirror is selected or not mirror.has_section_heading or mirror.section != selected.section
                or mirror.group_index != selected.group_index):
            continue
        url = _mirror_address(resolver, mirror, sections)
        if url is not None and url != skip_url:
            return mirror, url
    return None


def item_page_of(d, addresses=None, parsed_downloads=None, download_status=None, watched=None, watch_pending=False,
                 watch_unavailable=False):
    """The thread as one item of droidtop's item page (plugin-api.md 1.10, contract 3): its metadata, description,
    cover, mirrors and thread link as bundles, kept by droidtop for a day."""
    addresses = addresses or {}
    headings = _mirror_section_headings(d)
    meta = {"id": "meta", "kind": "metadata", "v": 1, "title": d.display_name}
    for key, value in (("version", d.version), ("developer", d.developer), ("engine", d.engine),
                       ("status", METADATA_STATUS.get(d.status))):
        if value is not None:
            meta[key] = value
    if d.score is not None and d.score > 0:
        meta["rating"] = _clamp(d.score / 5, 0.0, 1.0)
    if d.votes is not None:
        meta["votes"] = d.votes
    if d.tags:
        meta["tags"] = d.tags
    if d.last_updated is not None and d.last_updated > 0:
        meta["updated"] = d.last_updated * 1000
    facets = [meta]
    if d.description is not None or d.changelog is not None:
        about = {"id": "about", "kind": "description", "v": 1}
        if d.description is not None:
            about["overview"] = d.description
        if d.changelog is not None:
            about["changelog"] = d.changelog
        facets.append(about)
    if d.image is not None and d.image.startswith("https://"):
        facets.append({"id": "cover", "kind": "image", "v": 1, "role": "cover", "url": d.image, "alt": d.display_name})
    if download_status is not None:
        facets.append({"id": "dl-status", "kind": "info", "v": 1, "label": "Downloads", "sub": download_status})
    if d.mirrors or parsed_downloads is not None:
        if parsed_downloads is not None:
            entries = parsed_downloads
        else:
            entries = []
            for i, mirror in enumerate(d.mirrors):
                link = mirror_link(i, mirror)
                fits = _u16len(link) <= _MAX_MIRROR_LINK
                if not fits and i not in addresses:
                    continue
                entry = {"section": _mirror_section_label(headings, mirror), "host": mirror.label, "label": mirror.label}
                if fits:
                    entry["link"] = link
                if i in addresses:
                    entry["url"] = addresses[i]
                    entry["kind"] = "page"
                systems = systems_of(mirror.section)
                if systems:
                    entry["systems"] = systems
                entries.append(entry)
        facets.append({"id": "dl", "kind": "download", "v": 1, "entries": entries})
    facets.append({"id": "links", "kind": "links", "v": 1,
                   "entries": [{"kind": "source", "label": "F95zone thread", "url": d.url}]})
    if watch_unavailable:
        facets.append({"id": "watch", "kind": "info", "v": 1, "label": "Watch list",
                       "sub": "Could not read the saved watch list. Try reopening the game page."})
    elif watched is not None:
        facets.append({
            "id": "watch",
            "kind": "toggle",
            "v": 1,
            "label": "On my watch list",
            "sub": "Saved here, waiting to sync with F95zone" if watch_pending else "Your F95zone watch list",
            "value": watched,
            "call": {"op": "setWatched", "kind": "job", "args": {"id": str(d.id), "name": d.name}},
        })
    return {"source": "f95zone", "id": str(d.id), "ttl": 86400, "facets": facets}


def search_form():
    """`library.sources` `form`: one search field."""
    return _view("Search F95zone", [{"type": "text", "id": "query", "title": "Search", "value": ""}])


def search_result(t):
    """A result of `search` or `featured`. Its banner is its box art, first among its facets."""
    result = {
        "id": str(t.id),
        "title": t.title,
        "subtitle": t.creator,
        "columns": [t.version] if t.version is not None else [],
        "ref": {"id": str(t.id)},
    }
    if t.cover is not None:
        result["facets"] = [{"id": "cover", "kind": "image", "v": 1, "role": "cover", "url": t.cover, "alt": t.title}]
    return result


def detail_view(d, signed_in):
    """`library.sources` `detail`: what the thread is, a picker over its mirrors, and the one Download job."""
    headings = _mirror_section_headings(d)
    options = []
    for i, mirror in enumerate(d.mirrors):
        link = mirror_link(i, mirror)
        if _u16len(link) <= _MAX_MIRROR_LINK:
            options.append({"value": link, "label": "%s · %s" % (_mirror_section_label(headings, mirror), mirror.label)})
    items = []
    if d.version is not None:
        items.append({"type": "info", "id": "version", "title": "Version", "value": d.version})
    if d.developer is not None:
        items.append({"type": "info", "id": "developer", "title": "Developer", "value": d.developer})
    if d.engine is not None:
        items.append({"type": "info", "id": "engine", "title": "Engine", "value": d.engine})
    if d.status is not None:
        items.append({"type": "info", "id": "status", "title": "Status", "value": d.status})
    if d.description is not None:
        about = d.description[:600] + "…" if len(d.description) > 600 else d.description
        items.append({"type": "info", "id": "about", "title": "About", "subtitle": about})
    if signed_in is not True:
        items.append({
            "type": "info",
            "id": "signin",
            "title": "Could not check sign-in" if signed_in is None else "Sign in to download",
            "subtitle": "Open this result again to retry, or sign in to F95Zone." if signed_in is None
            else "F95zone shows download links to members.",
        })
        items.append({"type": "button", "id": "signin-button", "title": "Sign in to F95zone",
                      "action": {"kind": "job", "op": "signIn", "title": "Sign in to F95zone"}})
    elif not options:
        items.append({
            "type": "info",
            "id": "none",
            "title": "No download links available here",
            "subtitle": "Open the thread to see the links it lists." if not d.mirrors
            else "These links are too long for the download picker. Open the thread to choose a mirror.",
        })
    else:
        items.append({"type": "choice", "id": "mirror", "title": "Download from", "options": options,
                      "value": options[0]["value"]})
        items.append({"type": "button", "id": "acquire", "title": "Download", "action": {
            "kind": "job", "op": "acquire", "title": "Download %s" % d.display_name,
            "args": {"ref": {"id": str(d.id)}},
        }})
    if signed_in is True:
        args = {"ref": {"id": str(d.id)}, "openThread": True}
        if d.engine_id is not None:
            args["engine"] = d.engine_id
        items.append({"type": "button", "id": "open-thread", "title": "Open thread",
                      "action": {"kind": "job", "op": "acquire", "title": "Open F95Zone thread", "args": args}})
    return _view(d.display_name, items)


def settings_facets(signed_in, watched, synced_at, session_denied=False, pending=0):
    """`ui.facets` on the settings page: the watch list. The F95zone account is droidtop's own account row on this
    plugin's page, so no facet signs in, names the account or signs out."""
    if not session_denied and signed_in is not False:
        if signed_in is None:
            sub = "Could not check sign-in. Sync to try again."
        elif watched is None:
            sub = "Could not read the saved watch list."
        elif pending > 0:
            sub = "%d watched threads, %d waiting to sync" % (watched, pending)
        else:
            sub = "%d watched threads%s" % (watched, "" if synced_at > 0 else ", never synced")
        facet = {"id": "sync", "kind": "action", "v": 1, "targets": [SETTINGS_TARGET],
                 "label": "Sync the watch list now", "sub": sub, "call": {"op": "syncWatched", "kind": "job"}}
    else:
        facet = {"id": "watched", "kind": "info", "v": 1, "targets": [SETTINGS_TARGET], "label": "Watch list"}
        if watched is not None:
            facet["value"] = "%d threads" % watched
        if session_denied:
            facet["sub"] = "Allow sign-in access in F95zone Permissions to sync the watch list."
        elif watched is None:
            facet["sub"] = "Could not read the saved watch list."
        elif pending > 0:
            facet["sub"] = "%d waiting to sync. Sign in to F95Zone to send them." % pending
        else:
            facet["sub"] = "Sign in to F95Zone on this plugin page to sync."
    return {"facets": [facet]}


class _QueuedSync:
    def __init__(self):
        self.done = threading.Event()
        self.result = None
        self.error = None

    def get(self):
        self.done.wait()
        if self.error is not None:
            raise self.error
        return self.result


class F95Plugin:
    """The plugin's answers to droidtop's calls, by extension point and op (plugin-api.md 3: A2 sources, A3 metadata,
    A6 updates, C settings), and the jobs droidtop starts on it."""

    def __init__(self, host, client=None, now=None):
        self.services = Services(host)
        self._client = client
        self._now = now or _now_ms
        self._update_check_lock = threading.Lock()
        self._watch_lock = threading.Lock()
        self._queue_lock = threading.Lock()
        self._queued_sync = None

    @property
    def client(self):
        return self._client if self._client is not None else F95Client(self.services)

    # ------------------------------------------------------------ calls

    def handle(self, envelope):
        point, op = envelope.get("point"), envelope.get("op")
        raw_args, surface = envelope.get("args"), envelope.get("surface")
        if (not isinstance(point, str) or not isinstance(op, str)
                or (raw_args is not None and (not isinstance(raw_args, dict) or any(not isinstance(k, str) for k in raw_args)))
                or (surface is not None and not isinstance(surface, dict))):
            return Reply.error("INVALID_ARGS", "Invalid F95Zone action request.")
        args = raw_args or {}
        try:
            key = point + " " + op
            if key == "library.updates resolve":
                return self._resolve(args)
            if key == "library.updates check":
                # A check reads and writes the same history as every other check.
                with self._update_check_lock:
                    return self._check(args)
            if key == "library.updates match":
                return self._match(args)
            if key == "library.updates record":
                return self._record(args)
            if key == "library.sources form":
                return Reply.ok(search_form())
            if key == "library.sources search":
                return self._search(args)
            if key == "library.sources featured":
                return self._featured(args)
            if key == "library.sources detail":
                return self._detail(args)
            if key == "library.metadata match":
                return self._metadata_match(args, choosing=(surface or {}).get("place") == "pick")
            if key == "library.metadata fetch":
                return self._metadata_fetch(args)
            if key == "ui.facets get":
                target = args.get("target")
                return Reply.ok(self._facets(_dstr(target) if target is not None else ""))
            return Reply.error("UNSUPPORTED", "not offered: %s %s" % (point, op))
        except HostError as e:
            # The shared codes pass through as themselves (plugin-api.md 1.11, point 4); anything else is FAILED.
            return Reply.error(e.code if e.code in SHARED_CODES else "FAILED", e.message)
        except ValueError:
            return Reply.error("FAILED", UNREADABLE_PAGE)

    def job(self, point, op, args):
        """A job droidtop started: `op` on `point`. The result is `{ok, error?, values?}`; values are strings."""
        try:
            key = point + " " + op
            if key == "library.sources signIn":
                # A game page's Sign in: the job asks for the sign-in it needs, in droidtop's same web view and session.
                if not self.services.sign_in(LOGIN_URL, done_cookie=SIGNED_IN_COOKIE):
                    return self._done("F95Zone sign-in did not finish. Select Sign in to try again.")
                try:
                    summary = self.sync_watched()
                    return self._done("Signed in to F95Zone. %s" % summary)
                except HostError as error:
                    if error.code == "SIGN_IN_REQUIRED":
                        raise
                    return self._done("Signed in to F95zone. Watch-list sync stopped: %s" % error.message)
                except ValueError:
                    return self._done("Signed in to F95zone. The watch list could not sync. Try syncing it from F95zone settings.")
            # The settings page's "Sync the watch list now" (the manifest's declared settings); ui.facets is the older page's.
            if key in ("ui.settings syncWatched", "ui.facets syncWatched"):
                return self._done(self.sync_watched())
            if key == "ui.facets setWatched":
                return self._done(self.set_watched(args))
            if key == "library.sources acquire":
                return self._acquire(args)
            if key == "library.updates download":
                return self._download(args)
            return {"ok": False, "error": "not offered: %s %s" % (point, op)}
        except HostError as e:
            # Keep droidtop's recovery action even when the broker gave a code with no matching phrase in its message.
            # A sign-in message that already says so (the watch-list sync's "Sign in to F95zone first") is kept.
            if e.code == "SIGN_IN_REQUIRED" and e.message.lower().startswith("sign in to f95zone"):
                message = e.message
            else:
                message = {
                    "SIGN_IN_REQUIRED": SIGN_IN_FOR_LINKS,
                    "BROWSER_CHECK_REQUIRED": BROWSER_CHECK_FOR_DOWNLOADS,
                    "RATE_LIMITED": RATE_LIMITED_FOR_DOWNLOADS,
                }.get(e.code, e.message)
            return {"ok": False, "error": message}
        except ValueError:
            return {"ok": False, "error": UNREADABLE_PAGE}

    def on_event(self, event):
        """An event droidtop sent: a received context copy, or a sign-in through droidtop (the account's name for its
        account row, and the watch list). The answer starts no job."""
        if event == "context.received":
            try:
                self.take_received()
            except HostError:
                pass  # The copy stays droidtop's current one; it is read again at the next event.
            return {"ok": True}
        if event == "web.session.signed_in":
            try:
                self.sync_watched()
            except (HostError, ValueError):
                pass  # Sync updates the settings row before it reports the failure.
        return {"ok": True}

    def _set_watch_sync_status(self, status):
        try:
            self.services.set_setting_text("sync", sub=status)
        except HostError:
            pass

    @staticmethod
    def _done(message, more=None):
        values = {"message": message}
        values.update(more or {})
        return {"ok": True, "values": values}

    # ------------------------------------------------------------ updates (A6)

    def _resolve(self, args):
        """A person's pasted link or number, read without asking the site."""
        text = args.get("text")
        thread = parse_thread(text if isinstance(text, str) else "")
        if thread is None:
            return Reply.ok()
        return Reply.ok({"found": {"id": str(thread), "url": thread_url(thread)}})

    def _check(self, args):
        """droidtop's update round: a fast check of all, a full check only of threads whose stamp moved, and one
        notification for new versions found."""
        requested = args.get("ids")
        if requested is not None and not isinstance(requested, list):
            return Reply.error("INVALID_ARGS", "Expected a list of thread IDs")
        ids = list(dict.fromkeys(i for i in (_thread_id(v) for v in (requested or [])) if i is not None))
        if not ids:
            return Reply.ok({"answers": []})
        try:
            state = PluginState.from_json(self.services.read_json(_STATE_FILE, preserve_on_error=True))
        except HostError:
            raise HostError("FAILED", "Could not read saved F95Zone update history. Try again later.")
        except ValueError:
            raise HostError("FAILED", "Saved F95Zone update history is incomplete. The file was kept.")
        f95 = self.client
        # F95Checker's index first; when it cannot answer, each thread is read from F95zone (Droidtop/tracker#837).
        try:
            stamps = f95.fast_check(ids)
        except HostError as error:
            if error.code == "RATE_LIMITED":
                raise
            stamps = None
        answers, news, thread_failure = [], [], None
        for id in ids:
            last = state.checks.get(id)
            previous = last.version if last else None
            check = last or ThreadCheck(id=id)
            stamp = stamps.get(id) if stamps is not None else None
            use_index = stamp is not None
            if stamp is not None and (last is None or last.version is None or stamp > last.stamp):
                try:
                    detail = f95.full(id, stamp=stamp)
                except HostError as error:
                    if error.code == "RATE_LIMITED":
                        raise
                    detail = None
                if detail is None:
                    use_index = False
                else:
                    check.stamp, check.version, check.title = stamp, detail.version, detail.name
            if not use_index:
                try:
                    page = f95.from_page(id)
                except HostError as error:
                    if error.code != "FAILED":
                        raise
                    thread_failure = thread_failure or error
                    continue
                if page is None:
                    answers.append({"id": str(id), "gone": True})
                    continue
                # A thread title can omit its version even when the index knew it.
                check.version = page["version"] if page["version"] is not None else check.version
                check.title = page["name"]
            state.checks[id] = check
            version = check.version
            if version is not None and previous is not None and version != previous and check.notified != version:
                news.append("%s: %s" % (check.title if check.title is not None else "F95zone thread %d (name not given)" % id, version))
                check.notified = version
            answers.append({"id": str(id), "version": version, "url": thread_url(id)})
        if not answers and thread_failure is not None:
            raise thread_failure
        self.services.write_json(_STATE_FILE, state.to_json(), atomic=True)
        if news:
            self.services.notify(
                "New version on F95zone" if len(news) == 1 else "%d new versions on F95zone" % len(news),
                "\n".join(news[:8]),
            )
        return Reply.ok({"answers": answers})

    def _match(self, args):
        """Threads that may be the game called `title`: the person's own watched threads first, then the search."""
        title = args.get("title") if isinstance(args.get("title"), str) else ""
        key = name_key(title)
        context = Context.from_json(self.services.read_json(_CONTEXT_FILE))
        candidates, seen = [], set()
        for w in context.active:
            if key and name_key(w.name) == key and w.id not in seen:
                seen.add(w.id)
                c = {"id": str(w.id), "title": w.name}
                if w.version is not None:
                    c["version"] = w.version
                c["url"] = thread_url(w.id)
                c["note"] = "On your watch list" if w.installed is None else "On your watch list, %s installed" % w.installed
                candidates.append(c)
        for t in self.client.search(title, rows=15):
            if t.id in seen:
                continue
            seen.add(t.id)
            known = context.watched.get(t.id)
            note = [p for p in ("by %s" % t.creator if t.creator else None,
                                "on your watch list" if known is not None and known.watched else None) if p]
            c = {"id": str(t.id), "title": t.title}
            if t.version is not None:
                c["version"] = t.version
            c["url"] = thread_url(t.id)
            c["note"] = ", ".join(note)
            candidates.append(c)
        return Reply.ok({"candidates": candidates[:20]})

    # ------------------------------------------------------------ sources (A2)

    def _search(self, args):
        values = args.get("values") if isinstance(args.get("values"), dict) else {}
        query = args.get("query")
        if query is None:
            query = values.get("query")
        if not isinstance(query, str):
            query = ""
        if not sanitize_query(query):
            return Reply.ok({"results": []})
        return Reply.ok({"results": [search_result(t) for t in self.client.search(query)]})

    def _featured(self, args):
        """`library.sources` `featured` (Droidtop/tracker#612): F95zone's Latest Updates, newest first. Only PC games
        are listed, so a console's page gets none."""
        platform = args.get("platform")
        platform = platform.strip() if isinstance(platform, str) else ""
        if platform not in FEATURED_PLATFORMS:
            return Reply.ok({"results": []})
        limit = args.get("limit")
        limit = _clamp(int(limit) if _is_num(limit) else 20, 1, 60)
        results = self.client.latest(rows=limit)
        return Reply.ok({"results": [search_result(t) for t in results[:limit]]})

    def _detail(self, args):
        id = _thread_id(_field(args.get("ref"), "id"))
        if id is None:
            return Reply.error("INVALID_ARGS", "Missing thread")
        detail = self.client.full(id)
        if detail is None:
            return Reply.error("NOT_FOUND", "That thread is private, moved or deleted")
        return Reply.ok(detail_view(detail, signed_in=self._sign_in_status()))

    def _record(self, args):
        """`library.updates` `record`: the thread as droidtop's record page shows it, as contract 3's item.page
        bundles. Each download's `link` is the mirror's place and label, which `download` checks again."""
        id = _thread_id(args.get("id"))
        if id is None:
            return Reply.error("INVALID_ARGS", "Missing thread")
        detail = self.client.full(id)
        if detail is None:
            return Reply.error("NOT_FOUND", "That thread is private, moved or deleted")
        # Each mirror's address, read once from the thread page now (links are for members), so droidtop keeps it
        # with the record and opens it itself in its web view (Droidtop/tracker#599).
        addresses, parsed_downloads, download_status = {}, None, None
        sign_in = self._sign_in_status()
        if detail.mirrors and sign_in is not True:
            download_status = SIGN_IN_FOR_LINKS if sign_in is False else \
                "Could not check the account. Open F95zone settings and check your sign-in."
        if sign_in is True:
            try:
                page = self.services.http(detail.url, session=True)
                browser_check = check_page(page.body)
                if not browser_check and _signed_out_page(page):
                    # F95zone no longer honours the session droidtop keeps: clear it, so droidtop offers its sign-in.
                    self._end_session()
                    download_status = SIGN_IN_FOR_LINKS
                elif browser_check:
                    download_status = BROWSER_CHECK_FOR_DOWNLOADS
                elif page.status == 429:
                    download_status = RATE_LIMITED_FOR_DOWNLOADS
                elif page.status == 200:
                    parsed_downloads, message = self.services.parse_thread_downloads(starter_post(page.body))
                    if parsed_downloads is None:
                        addresses = mirror_addresses(detail, page.body)
                        if not addresses and message is not None:
                            download_status = re.sub(r"[.!?]$", "", message, count=1) + ". Open the thread to choose a mirror."
            except HostError as error:
                download_status = {
                    "SIGN_IN_REQUIRED": SIGN_IN_FOR_LINKS,
                    "BROWSER_CHECK_REQUIRED": BROWSER_CHECK_FOR_DOWNLOADS,
                    "RATE_LIMITED": RATE_LIMITED_FOR_DOWNLOADS,
                }.get(error.code, download_status)
        watched, watch_pending = None, False
        try:
            context = self._read_watch_context()
            entry = context.watched.get(id)
            watched = entry is not None and entry.watched
            watch_pending = entry is not None and context.needs_watch_sync(entry)
        except HostError:
            pass  # The game page still works when the plugin cannot establish its watch state.
        item = item_page_of(detail, addresses=addresses, parsed_downloads=parsed_downloads,
                            download_status=download_status, watched=watched, watch_pending=watch_pending,
                            watch_unavailable=watched is None)
        lookup_incomplete = parsed_downloads is None and len(addresses) < len(detail.mirrors)
        if watched is None or watch_pending or lookup_incomplete or download_status is not None:
            item["ttl"] = 60
        return Reply.ok({"items": [item]})

    def _end_session(self):
        """The session F95zone answered as a guest is over: cleared, so droidtop shows the account signed out."""
        try:
            self.services.sign_out()
            self._set_watch_sync_status("Sign in to sync your watch list")
        except HostError:
            pass

    def _download(self, args):
        """`library.updates` `download`, a job: the mirror the person picked on droidtop's record page."""
        id = _thread_id(args.get("id"))
        if id is None:
            return {"ok": False, "error": "Missing thread"}
        return self._acquire_mirror(id, args.get("link"))

    def _acquire(self, args):
        """The person's Download: the thread page gives the chosen mirror's link, droidtop's web view opens it with
        the session, and the file the page starts is handed back as the acquire reply's download."""
        id = _thread_id(_field(args.get("ref"), "id"))
        if id is None:
            return {"ok": False, "error": "Missing thread"}
        if args.get("openThread") is True:
            files, expired = self.services.open_in_session(thread_url(id), max=16)
            if files:
                more = self._download_fields(files)
                engine = args.get("engine")
                if isinstance(engine, str) and engine in ENGINE_IDS.values():
                    more["engine"] = engine
                return self._done("Downloading from F95Zone", more)
            return {"ok": False, "error": "That link expired. Open the thread and choose a current mirror." if expired
                    else "The thread closed without a download."}
        return self._acquire_mirror(id, _field(args.get("values"), "mirror"))

    def _acquire_mirror(self, id, choice, refresh_expired=True):
        if not isinstance(choice, str) or not choice.strip():
            return {"ok": False, "error": "Choose a download mirror on the F95Zone thread page."}
        gone = "That download choice is no longer available. Reopen the thread page and choose a current mirror."
        if _mirror_index(choice) is None:
            return {"ok": False, "error": gone}
        signed_in = self._sign_in_status()
        if signed_in is None:
            return {"ok": False, "error": "Droidtop couldn’t check your F95Zone sign-in. Check the account in F95Zone settings, then retry the download."}
        if not signed_in:
            raise HostError("SIGN_IN_REQUIRED", SIGN_IN_FOR_LINKS)
        detail = self.client.full(id)
        if detail is None:
            return {"ok": False, "error": "That thread is private, moved or deleted"}
        index = mirror_for(detail, choice)
        if index is None:
            return {"ok": False, "error": gone}
        page = self.services.http(detail.url, session=True)
        if check_page(page.body):
            raise HostError("BROWSER_CHECK_REQUIRED", "F95zone showed a browser check. Open the thread in Droidtop’s browser, complete the check, then retry the download.")
        if page.status == 429:
            raise HostError("RATE_LIMITED", "F95zone asked to slow down. Try again later.")
        if _signed_out_page(page):
            self._end_session()
            raise HostError("SIGN_IN_REQUIRED", SIGN_IN_FOR_LINKS)
        if page.status != 200:
            return {"ok": False, "error": http_error("F95zone", page.status)}
        route = mirror_for_download(detail, page.body, index)
        if route is None:
            return {"ok": False, "error": "The selected mirror is unavailable. Open the thread to choose a current mirror."}
        files, expired = self.services.open_in_session(route[1], max=16)
        if not files and expired:
            if refresh_expired:
                return self._acquire_mirror(id, choice, refresh_expired=False)
            alternate = mirror_for_download(detail, page.body, index, skip_url=route[1])
            if alternate is not None:
                route = alternate
                files, expired = self.services.open_in_session(route[1], max=16)
        if not files:
            return {"ok": False, "error": "That link expired. Reopen the thread and choose a current mirror." if expired
                    else "No download was captured. Retry the mirror, or choose another one from the thread."}
        title = detail.name if detail.name is not None else "F95zone thread %d" % id
        more = self._download_fields(files)
        if detail.engine_id is not None:
            # droidtop pins the placed game to this engine's player (plugin-api 1.6, engine hint).
            more["engine"] = detail.engine_id
        return self._done("Downloading %s from %s" % (title, route[0].label), more)

    @staticmethod
    def _download_fields(files):
        return {"download": _json(files[0])} if len(files) == 1 else {"downloads": _json(files)}

    # ------------------------------------------------------------ metadata (A3)

    def _metadata_match(self, args, choosing):
        linked = _thread_id(_field(args.get("sourceLinks"), SOURCE_KEY))
        if linked is not None:
            detail = None
            if choosing:
                try:
                    detail = self._scrape_thread(linked)
                except (HostError, ValueError):
                    pass  # Keep the existing link visible even when its name cannot be loaded.
            candidate = {"ids": {"thread": str(linked)}, "confidence": 1.0}
            if detail is not None and detail.name is not None:
                candidate["title"] = detail.name
            if detail is not None and detail.developer is not None:
                candidate["developer"] = detail.developer
            return Reply.ok({"candidates": [candidate]})
        # An unlinked game is searched by its title and its folder's name, and only exact names count.
        folder = _field(args.get("folder"), "name")
        if not isinstance(folder, str):
            folder = args.get("fileName") if isinstance(args.get("fileName"), str) else ""
        title = args.get("title") if isinstance(args.get("title"), str) else ""
        queries = {}
        for query in (title, folder_title(folder)):
            key = name_key(query)
            if key:
                queries.setdefault(key, query)
        found, failure = {}, None
        for key, query in queries.items():
            try:
                for t_title, t_id in self._scrape_search(key, query):
                    if name_key(t_title) == key:
                        found.setdefault(t_id, t_title)
            except ValueError as error:
                # An automatic match needs every query before it can decide uniqueness.
                if not choosing:
                    raise
                failure = failure or error
            except HostError as error:
                if not choosing or not found:
                    raise
                # Keep matches already found; a host refusal can apply to later queries too, so stop.
                failure = error
                break
        if not found and failure is not None:
            raise failure
        confidence = 0.95 if failure is None and len(found) == 1 else 0.6
        return Reply.ok({"candidates": [
            {"ids": {"thread": str(i)}, "confidence": confidence, "title": t} for i, t in found.items()
        ]})

    def _metadata_fetch(self, args):
        id = _thread_id(_field(args.get("ids"), "thread"))
        if id is None:
            return Reply.error("INVALID_ARGS", "Missing thread")
        detail = self._scrape_thread(id)
        if detail is None:
            return Reply.error("NOT_FOUND", "That thread is private, moved or deleted")
        # The thread this game is, so droidtop links the game to it.
        out = {"sourceLinks": {SOURCE_KEY: str(id)}}
        if detail.name is not None:
            out["title"] = detail.name
        if detail.image is not None:
            out["cover"] = detail.image  # The thread's banner: droidtop fetches it itself as the cover.
        if detail.description is not None:
            out["description"] = detail.description
        if detail.developer is not None:
            out["developer"] = detail.developer
        if detail.engine is not None:
            out["genre"] = detail.engine
        if detail.score is not None and detail.score > 0:
            out["rating"] = _clamp(detail.score / 5, 0.0, 1.0)
        return Reply.ok(out)

    def _fresh(self, name):
        try:
            kept = self.services.read_json(name)
        except (HostError, ValueError):
            return None
        if not isinstance(kept, dict) or not _is_int(kept.get("at")):
            return None
        age = self._now() - kept["at"]
        return kept if 0 <= age < SCRAPE_CACHE_MS else None

    def _keep(self, name, value):
        try:
            record = {"at": self._now()}
            record.update(value)
            self.services.write_json(name, record, atomic=True)
        except HostError:
            pass  # Over the data quota: this answer is still good, it is only not kept.

    def _scrape_search(self, key, query):
        """A scrape search's threads as (title, id), from the cache when it is under a week old."""
        name = "cache/search-%s.json" % key
        kept = self._fresh(name)
        threads = kept.get("threads") if kept else None
        if isinstance(threads, list) and all(
                isinstance(r, dict) and _is_int(r.get("id")) and r["id"] > 0
                and isinstance(r.get("title"), str) and r["title"].strip() for r in threads):
            return [(r["title"], r["id"]) for r in threads]
        found = [(t.title, t.id) for t in self.client.search(query, rows=15)]
        self._keep(name, {"threads": [{"id": i, "title": t} for t, i in found]})
        return found

    def _scrape_thread(self, id):
        """A thread's details for the scrape, from the cache when it is under a week old. A gone thread is not kept."""
        name = "cache/full-%d.json" % id
        kept = self._fresh(name)
        root = kept.get("index") if kept else None
        if isinstance(root, dict):
            return ThreadDetail.parse(id, root)
        fresh = self.client.full_json(id)
        if fresh is None:
            return None
        detail = ThreadDetail.parse(id, fresh)
        self._keep(name, {"index": fresh})
        return detail

    # ------------------------------------------------------------ settings and the watch list (C)

    def _sign_in_status(self):
        try:
            return self.services.signed_in()
        except HostError:
            return None

    def _facets(self, target):
        """`ui.facets` `get`: the plugin's settings page (plugin-api.md 1.10); no other target is declared."""
        if target != SETTINGS_TARGET:
            return {"facets": []}
        signed_in, session_denied = None, False
        try:
            signed_in = self.services.signed_in()
        except HostError as error:
            session_denied = error.code == "PERMISSION_DENIED"
        context = None
        try:
            context = self._read_watch_context()
        except HostError:
            pass  # Keep settings visible so the person can retry or sign in.
        return settings_facets(
            signed_in=signed_in,
            session_denied=session_denied,
            watched=len(context.active) if context is not None else None,
            synced_at=context.site_synced_at if context is not None else 0,
            pending=0 if context is None else sum(1 for w in context.watched.values() if context.needs_watch_sync(w)),
        )

    def set_watched(self, args):
        """The record page's watch switch, a job: watched or unwatched here at once, then the watch list syncs."""
        with self._queue_lock:
            self._queued_sync = None
        with self._watch_lock:
            return self._set_watched(args)

    def _set_watched(self, args):
        id = _thread_id(args.get("id"))
        if id is None:
            raise HostError("INVALID_ARGS", "Missing thread")
        value = args.get("value")
        if not (isinstance(value, bool) or value in ("true", "false")):
            raise HostError("INVALID_ARGS", "Choose whether to watch this thread.")
        on = value is True or value == "true"
        context = self._read_watch_context()
        now = context.next_watch_timestamp(self._now())
        known = context.watched.get(id)
        name = args.get("name").strip() if isinstance(args.get("name"), str) else ""
        if known is None:
            context.watched[id] = WatchedThread(id=id, name=name, changed_at=now, watched=on)
        else:
            if not known.name.strip() and name:
                known.name = name
                known.field_at["name"] = now
            known.watched = on
            known.changed_at = now
            known.field_at["watched"] = now
        self._save_and_publish_context(context)
        try:
            self._sync_watched()
            return "Watching this thread on F95Zone." if on else "Stopped watching this thread on F95Zone."
        except HostError as error:
            if error.code == "SIGN_IN_REQUIRED":
                return ("On your watch list here. Sign in to F95zone to send it there" if on
                        else "Off your watch list here. Sign in to F95zone to send it there")
            return "Watch-list change saved here. F95zone sync stopped: %s" % error.message
        except ValueError:
            return "Watch-list change saved here. F95zone sent an unreadable response. Try syncing again."

    def _save_and_publish_context(self, context):
        """Keep local changes before publishing them to paired devices; record the copy keys only after publication."""
        self.services.write_json(_CONTEXT_FILE, context.to_json(), atomic=True)
        try:
            self.services.context_open(CONTEXT_ID, CONTEXT_FIELDS)
            self.services.context_publish(CONTEXT_ID, context.to_copy())
            keys = {w.id for w in context.active}
            if keys == context.copy_keys:
                return
            context.copy_keys = keys
            self.services.write_json(_CONTEXT_FILE, context.to_json(), atomic=True)
        except HostError:
            pass  # Publication and its bookkeeping can be retried after the local watch change is saved.

    def take_received(self):
        """The `context.received` event: droidtop made a merged copy current; it is brought into the watch list."""
        with self._queue_lock:
            self._queued_sync = None
        with self._watch_lock:
            return self._take_received()

    def _take_received(self):
        records = self.services.context_copy(CONTEXT_ID).get("records")

        def bad(key, row):
            if not isinstance(key, str) or (_try_int(key) or 0) <= 0 or not isinstance(row, dict):
                return True
            return any(row.get(f) is not None and not isinstance(row.get(f), str)
                       for f in ("name", "version", "installed", "finished", "notes"))

        if not isinstance(records, dict) or any(bad(k, r) for k, r in records.items()):
            raise HostError("FAILED", "The paired device sent an unreadable watch list.")
        context = self._read_watch_context()
        changed = context.take_copy(records, context.next_watch_timestamp(self._now()))
        if changed:
            self.services.write_json(_CONTEXT_FILE, context.to_json(), atomic=True)
        return changed

    def sync_watched(self):
        """Reads the watch list from F95zone, sends it what was changed here, and keeps the result as the context.
        A sync asked for while one is queued or running answers with that one."""
        with self._queue_lock:
            queued = self._queued_sync
            owner = queued is None
            if owner:
                queued = self._queued_sync = _QueuedSync()
        if not owner:
            return queued.get()
        try:
            with self._watch_lock:
                queued.result = self._sync_watched()
        except BaseException as error:  # handed to every caller waiting on this sync
            queued.error = error
        finally:
            with self._queue_lock:
                if self._queued_sync is queued:
                    self._queued_sync = None
            queued.done.set()
        return queued.get()

    def _sync_watched(self):
        try:
            return self._sync_watched_once()
        except HostError as error:
            if error.code == "SIGN_IN_STATUS_UNAVAILABLE":
                self._set_watch_sync_status("Could not check sign-in. Sync to try again.")
            elif error.code == "PERMISSION_DENIED":
                self._set_watch_sync_status("Allow sign-in access in F95zone Permissions to sync your watch list.")
            elif error.code == "BROWSER_CHECK_REQUIRED":
                self._set_watch_sync_status(error.message)
            elif error.code != "SIGN_IN_REQUIRED":
                self._set_watch_sync_status("Watch-list sync stopped. Try syncing again.")
            raise
        except ValueError:
            self._set_watch_sync_status("Watch-list sync stopped. Try syncing again.")
            raise

    def _sync_watched_once(self):
        try:
            signed_in = self.services.signed_in()
        except HostError as error:
            if error.code == "PERMISSION_DENIED":
                raise HostError("PERMISSION_DENIED", "Allow sign-in access in F95zone Permissions to sync your watch list.")
            raise HostError("SIGN_IN_STATUS_UNAVAILABLE", "Droidtop couldn’t check your F95Zone sign-in. Check the account in F95Zone settings, then sync again.")
        if not signed_in:
            self._set_watch_sync_status("Sign in to sync your watch list")
            raise HostError("SIGN_IN_REQUIRED", "Sign in to F95zone first")
        context = self._read_watch_context()
        site, csrf = {}, None
        for page in range(1, 51):
            answer = self.services.http("https://f95zone.to/watched/threads?page=%d" % page, session=True)
            self._require_watch_page(answer)
            token = csrf_token(answer.body)
            if token is None:
                raise HostError("FAILED", "F95zone sent a page without its watch-list form. Try again later.")
            csrf = csrf or token
            if page == 1:
                name = account_name(answer.body)
                if name is not None:
                    self.services.set_account(name)
            found = watched_threads(answer.body)
            has_next = _has_next_watch_page(answer.body)
            if not found and (page > 1 or has_next or not _EMPTY_WATCH_LIST.search(answer.body)):
                raise HostError("FAILED", "F95zone did not send the complete watch list. Try again later.")
            if any(k in site for k in found):
                raise HostError("FAILED", "F95zone showed the same thread on more than one watch-list page. Try syncing again later.")
            site.update(found)
            if not has_next:
                break
            if page == 50:
                raise HostError("FAILED", "F95zone did not send the complete watch list. Try again later.")
        pending = context.pending_for_site(site)
        sent = 0
        try:
            for thread, watch in pending.items():
                if csrf is None:
                    raise HostError("SIGN_IN_REQUIRED", "Sign in to F95zone again before syncing changes.")
                answer = self.services.http(
                    "https://f95zone.to/threads/%d/watch" % thread,
                    method="POST",
                    session=True,
                    headers={"Content-Type": "application/x-www-form-urlencoded"},
                    body="_xfToken=%s&_xfResponseType=json&_xfWithData=1%s" % (quote_plus(csrf), "" if watch else "&stop=1"),
                )
                self._require_watch_page(answer)
                try:
                    result = json.loads(answer.body)
                except ValueError:
                    raise HostError("FAILED", "F95zone did not confirm the watch-list change. Try again later.")
                if not isinstance(result, dict) or result.get("status") != "ok":
                    raise HostError("FAILED", "F95zone did not confirm the watch-list change. Try again later.")
                sent += 1
                if watch:
                    known = context.watched.get(thread)
                    site[thread] = known.name if known is not None else ""
                else:
                    site.pop(thread, None)
            context.merge_site(site, context.next_watch_timestamp(self._now()))
            self._save_and_publish_context(context)
        except HostError as error:
            if sent == 0:
                raise
            raise HostError(error.code, "F95zone confirmed %d watch-list changes before sync stopped. %s" % (sent, error.message))
        self._set_watch_sync_status("%d watched threads" % len(context.active))
        return "Watch list: %d threads%s" % (len(context.active), ", %d changes sent to F95zone" % sent if sent > 0 else "")

    def _read_watch_context(self):
        saved = self.services.read_json(_CONTEXT_FILE, preserve_on_error=True)
        if saved is None:
            return Context()
        message = "Saved watch data could not be read. Try again later."
        rows = saved.get("watched") if isinstance(saved, dict) else None
        if not isinstance(rows, list):
            raise HostError("FAILED", message)
        ids = set()
        for row in rows:
            id = row.get("id") if isinstance(row, dict) else None
            if (not _is_num(id) or not math.isfinite(id) or id <= 0 or id != int(id) or int(id) in ids):
                raise HostError("FAILED", message)
            ids.add(int(id))
        try:
            return Context.from_json(saved)
        except (TypeError, ValueError, KeyError):
            raise HostError("FAILED", message)

    def _require_watch_page(self, answer):
        """An incomplete snapshot must never turn missing pages into remote removals."""
        if check_page(answer.body):
            raise HostError("BROWSER_CHECK_REQUIRED", "F95zone needs a browser check. Open F95zone in Droidtop’s browser, complete the check yourself, then sync again.")
        if _signed_out_page(answer):
            self._end_session()
            raise HostError("SIGN_IN_REQUIRED", "Sign in to F95zone again before syncing the watch list.")
        if answer.status == 429:
            raise HostError("RATE_LIMITED", "F95zone asked to slow down.")
        if answer.status != 200:
            raise HostError("FAILED", http_error("F95zone", answer.status))


# ================================================================ droidtop's entry points (plugin-api.md 1.3)

_PLUGIN = None
_PLUGIN_LOCK = threading.Lock()


def _plugin():
    global _PLUGIN
    with _PLUGIN_LOCK:
        if _PLUGIN is None:
            _PLUGIN = F95Plugin(gg.raw_call)
        return _PLUGIN


def handle(call_json):
    """The envelope in, the reply out, both as JSON text."""
    envelope = json.loads(call_json)
    if not isinstance(envelope, dict):
        return json.dumps(Reply.error("INVALID_ARGS", "Invalid F95Zone action request."))
    return json.dumps(_plugin().handle(envelope))


def start_job(job_id, call, report):
    """A job: droidtop's bootstrap runs this on a thread of its own and polls for the result."""
    if isinstance(call, str):
        call = json.loads(call)
    if not isinstance(call, dict) or not call:
        return json.dumps({"ok": False, "error": "Missing job envelope"})
    args = call.get("args")
    return json.dumps(_plugin().job(
        call.get("point") if isinstance(call.get("point"), str) else "",
        call.get("op") if isinstance(call.get("op"), str) else "",
        args if isinstance(args, dict) else {},
    ))


def cancel_job(job_id):
    # Every job here is one request at a time and ends on its own; nothing to stop mid-way.
    return "{}"


def on_event(payload_json):
    payload = json.loads(payload_json) if isinstance(payload_json, str) else (payload_json or {})
    event = payload.get("event") if isinstance(payload, dict) else None
    return json.dumps(_plugin().on_event(event if isinstance(event, str) else ""))
