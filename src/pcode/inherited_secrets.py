"""Which variables pcode inherited look like secrets, so their values can be hidden.

Nobody told pcode about these: a shell profile or an `.envrc` exported them, and
every command an agent runs inherits them. One stray `env` or bash `declare`
would put them all in the conversation. `observe` hands their values to
`session_secrets.STORE`, which masks them wherever it masks shared secrets.

A guess either way costs something. A missed key can leak; masking an ordinary
word (`DB_PASSWORD=postgres`) would rewrite unrelated output. So a telling name
alone isn't enough: the value must not read as a path, a number or a plain word.
`mask_env` and `unmask_env` settle the wrong guesses by name.

With `inherited_secrets` set to `withhold`, commands don't get them at all unless
they name them in the shell tool's `secrets`.
"""

from __future__ import annotations

import os
import re
from collections.abc import Mapping
from urllib.parse import unquote

from pcode.session_secrets import MAX_LENGTH, MIN_LENGTH, STORE

_NAME = re.compile(
    r"(?:^|_)(?:TOKEN|SECRET|PASSWORD|PASSWD|PASSPHRASE|PASS|PWD|CREDENTIALS?|APIKEY|KEY|PAT"
    r"|AUTH|COOKIE)(?:_|$)|(?:TOKEN|SECRET|PASSWORD|APIKEY)$",
    re.IGNORECASE,
)
# What a name says about a secret rather than being one: `TLS_KEY_FILE`, `DB_AUTH_USER`.
_ABOUT = re.compile(
    r"_(?:FILE|FILENAME|PATH|DIR|NAME|USER|USERNAME|EMAIL|HOST|PORT|PREFIX|SUFFIX|MODE|TYPE|KIND"
    r"|URL|URI|ENDPOINT|TTL|EXPIRY|EXPIRES|EXPIRATION|REGION|VERSION|METHOD|ALGORITHM|ALG|HELPER"
    r"|SOCK|LENGTH|LEN|COUNT|SIZE|LIMIT|FORMAT|ENABLED|DISABLED)$",
    re.IGNORECASE,
)
# Names that leave no doubt what the value is.
_CERTAIN = re.compile(r"(?:TOKEN|SECRET|PASSWORD|PASSWD|PASSPHRASE)$", re.IGNORECASE)
# Values that are secrets whatever they are called.
_SHAPE = re.compile(
    r"gh[pousr]_\w{12,}|github_pat_\w{12,}|glpat-[\w-]{12,}|sk-[\w-]{12,}|xox[abeoprs]-[\w-]{8,}"
    r"|(?:AKIA|ASIA)[A-Z0-9]{12,}|AIza[\w-]{20,}|npm_\w{12,}|hf_\w{12,}"
    r"|eyJ[\w-]+\.[\w-]+\.[\w-]*|-----BEGIN [A-Z ]*PRIVATE KEY-----"
    r"|https://hooks\.slack\.com/services/\S+"
)
_URL = re.compile(r"[A-Za-z][\w+.-]*://(?:(?P<user>[^/\s:@]*)(?::(?P<password>[^/\s@]*))?@)?")
# Not secrets themselves: where one is kept, or a setting.
_PLAIN = re.compile(r"[\d.,:-]+|true|false|yes|no|on|off|none|null", re.IGNORECASE)
_PATH = re.compile(r"~|\.{0,2}/")
# A single-case word or a few joined ones, short enough to have been typed by hand.
_WORDS = re.compile(r"(?:[a-z]+|[A-Z]+)(?:[ _.-](?:[a-z]+|[A-Z]+))*")
_WORDS_LENGTH = 20
# One word this long under a certain name is likelier generated than `postgres`.
_CERTAIN_LENGTH = 12


def _is_path(value: str) -> bool:
    """Whether `value` names a file (or a list of them). Base64 may start with a slash too."""
    if not _PATH.match(value):
        return False
    first = os.path.expanduser(value.split(os.pathsep)[0])
    parent = os.path.dirname(first)
    return os.path.exists(first) or (parent not in ("", "/") and os.path.isdir(parent))


def secret_part(name: str, value: str, *, forced: bool = False) -> str:
    """The part of a variable that is secret: all of it, a URL's password, or "" for none."""
    if not value or name.startswith("DIRENV_"):
        return ""
    if url := _URL.match(value):
        # Only the password, so a database's host and name stay readable.
        inside = unquote(url["password"] or "") or (
            url["user"] if url["user"] and _SHAPE.match(url["user"]) else ""
        )
        if inside:
            return "" if not forced and _is_ordinary(inside) else inside
        return value if forced or _SHAPE.match(value) else ""
    if forced or _SHAPE.match(value):
        return value
    if not _NAME.search(name) or _ABOUT.search(name):
        return ""
    if _CERTAIN.search(name) and len(value) >= _CERTAIN_LENGTH and value.isalpha():
        return value
    return value if not _is_ordinary(value) else ""


def _is_ordinary(value: str) -> bool:
    return bool(
        _PLAIN.fullmatch(value)
        or (len(value) < _WORDS_LENGTH and _WORDS.fullmatch(value))
        or _is_path(value)
    )


def _names(preferences: Mapping[str, str], key: str) -> frozenset[str]:
    return frozenset(name.strip() for name in (preferences.get(key) or "").split(",") if name)


def find(env: Mapping[str, str], preferences: Mapping[str, str] | None = None) -> dict[str, str]:
    """The variables in `env` that look like secrets, each with the part to hide."""
    if preferences is None:
        from pcode.preferences import load_preferences

        preferences = load_preferences()
    always, never = _names(preferences, "mask_env"), _names(preferences, "unmask_env")
    return {
        name: part
        for name, value in env.items()
        if name not in never and (part := secret_part(name, value, forced=name in always))
    }


def observe(env: Mapping[str, str]) -> dict[str, str]:
    """Hide the secrets in `env` from now on. Returns what `find` did."""
    found = find(env)
    STORE.observe(
        (name, value.strip())
        for name, value in found.items()
        # Shorter ones would match ordinary text, longer ones slow every request down.
        if MIN_LENGTH <= len(value.strip()) <= MAX_LENGTH
    )
    return found


def withheld(env: Mapping[str, str]) -> dict[str, str]:
    """The variables commands must ask for by name, with their whole values."""
    from pcode.preferences import SETTINGS, load_preferences

    preferences = load_preferences()
    setting = preferences.get("inherited_secrets", SETTINGS["inherited_secrets"].default)
    if setting != "withhold":
        return {}
    return {name: env[name] for name in find(env, preferences)}
