"""Secrets the user shared with this session, and keeping their values from the model.

Values live only in this process's memory: nothing here writes them to disk, and
a restarted session asks again. The model works with names. A shared secret is
usable in one of two ways, which the user sees before typing it:

- by commands: `shell(secrets=[NAME])` puts it in that one command's environment;
- by hosts: only `secret_request` can use it, and only towards those hosts, so no
  command ever holds the value.

`redact` swaps every value (and its common encodings) for `[secret:NAME]`. That
stops a value from being printed by accident. Values pcode merely inherited
(`pcode.inherited_secrets`) are hidden the same way, but can't be asked for here.
It can't stop a command that was given a secret from transforming it on purpose or
sending it somewhere.

The job supervisor imports this module too, so keep its imports to the standard library.
"""

from __future__ import annotations

import base64
import json
import mmap
import re
import threading
from collections.abc import Callable, Iterable, Mapping
from dataclasses import dataclass
from functools import cached_property
from pathlib import Path
from urllib.parse import quote, quote_plus

# Shorter values would match ordinary text everywhere.
MIN_LENGTH = 8
# Every request is searched for every value; this fits any key or certificate.
MAX_LENGTH = 8_192
# A multi-line value's lines are matched one by one too, when long enough to be distinctive.
_MIN_LINE = 16
# A piece of a value at the edge of a cut-off read shorter than this is left alone.
_MIN_FRAGMENT = 4
# Texts of at least this length are remembered as clean, this many at a time.
_REMEMBER = 200
_REMEMBERED = 4_096
# direnv's record of what it changed: compressed, so the values inside match no pattern.
# Matched by name, since every nested `direnv exec` makes a new one. The gap allows for
# `NAME=x`, `NAME x` (fish), JSON, and JSON inside a string.
_DIFF_NAME = "DIRENV_DIFF"
_DIFF_GAP = r"[\\\"'\s:=$]"
# Its values are zlib data in base64, which always starts like this.
_DIFF_VALUE = re.compile(rf"({_DIFF_NAME}{_DIFF_GAP}{{1,8}})(eJ[\w-]{{14,}}=*)", re.ASCII)
_DIFF_TAIL = re.compile(rf"{_DIFF_NAME}{_DIFF_GAP}{{0,8}}[\w-]*=*\Z", re.ASCII)
_DIFF_VALUE_BYTES = re.compile(_DIFF_VALUE.pattern.encode())
# What follows directly on a masked one was printed after the mask.
_DIFF_REST_BYTES = re.compile(rb"(\[secret:%s\**\])([\w-]+=*)" % _DIFF_NAME.encode())
_DIFF_LAST_BYTES = re.compile(rb"\[secret:%s\**\]\Z" % _DIFF_NAME.encode())
_PADDED = re.compile(r"\[secret((?::[A-Za-z_][A-Za-z0-9_]*)?)\*+\]")


@dataclass(frozen=True)
class Secret:
    name: str
    value: str
    # Whether shell commands may be given it.
    commands: bool = False
    # Hosts `secret_request` may send it to, as `secret_http.host_key` spells them.
    hosts: frozenset[str] = frozenset()

    def allows(self, *, commands: bool, hosts: Iterable[str]) -> bool:
        return (self.commands or not commands) and self.hosts.issuperset(hosts)

    def uses(self) -> str:
        """What it may be used for, in words."""
        ways = ["shell commands"] if self.commands else []
        if self.hosts:
            ways.append("requests to " + ", ".join(sorted(self.hosts)))
        return " and ".join(ways)


def clean_value(value: str) -> str:
    """A pasted value without stray outer whitespace; a multi-line one ends in a newline."""
    value = value.replace("\r\n", "\n").strip()
    if "\0" in value:
        raise ValueError("Values cannot contain NUL characters.")
    if len(value) < MIN_LENGTH:
        raise ValueError(
            f"Values shorter than {MIN_LENGTH} characters can't be hidden reliably, "
            "so they can't be shared."
        )
    if len(value) > MAX_LENGTH:
        raise ValueError(f"Values longer than {MAX_LENGTH:,} characters can't be shared.")
    return value + "\n" if "\n" in value else value


def _base64_forms(data: bytes) -> set[str]:
    """What `data` looks like inside base64, wherever it starts (`user:VALUE` shifts it)."""
    forms = set()
    for shift, skip in ((0, 0), (1, 2), (2, 3)):
        padded = b"\0" * shift + data
        # Only characters made of `data` alone; the ones at the edges mix in neighbours.
        piece = slice(skip, len(padded) * 8 // 6)
        forms.add(base64.b64encode(padded).decode()[piece])
        forms.add(base64.urlsafe_b64encode(padded).decode()[piece])
    return forms


def patterns(value: str) -> set[str]:
    """Every spelling of `value` that `redact` looks for."""
    core = value.strip()
    data = core.encode()
    found = {
        core,
        json.dumps(core)[1:-1],
        json.dumps(core, ensure_ascii=False)[1:-1],
        quote(core, safe=""),
        quote(core),
        quote_plus(core),
        data.hex(),
        data.hex().upper(),
        *_base64_forms(data),
    }
    if "\n" in core:
        # Read or printed a line at a time, a key's lines are as secret as the whole.
        lines = (line.strip() for line in core.splitlines())
        found.update(x for x in lines if len(x) >= _MIN_LINE and not x.startswith("-----"))
    return found


class Redactor:
    """Replaces known values in text. Built from `(name, value)` pairs."""

    def __init__(self, values: Iterable[tuple[str, str]]) -> None:
        self.names: dict[str, str] = {}
        for name, value in values:
            for pattern in patterns(value):
                self.names.setdefault(pattern, name)
        # Longest first, so a value containing another is replaced whole.
        self.patterns = sorted(self.names, key=len, reverse=True)
        # Longest pattern in a log, for `scrub_file` to look back over.
        self._reach = max(map(len, self.patterns), default=0) * 4
        # Long texts already found clean: the same history is checked on every request.
        self._clean: set[str] = set()

    def redact(self, text: str, *, cut: bool = False) -> str:
        """`text` without the values; `cut` when its start was cut off, perhaps mid-value."""
        if text in self._clean:
            return text
        found = self._redact(text, cut)
        if not cut and found == text and len(text) >= _REMEMBER:
            if len(self._clean) >= _REMEMBERED:
                self._clean.clear()
            self._clean.add(text)
        return found

    def _redact(self, text: str, cut: bool) -> str:
        if cut and (size := self._leading_fragment(text)):
            text = "[secret]" + text[size:]
        if found := self._finder(text):
            text = found.sub(lambda match: f"[secret:{self.names[match[0]]}]", text)
        if _DIFF_NAME in text:
            text = _DIFF_VALUE.sub(rf"\1[secret:{_DIFF_NAME}]", text)
        return _PADDED.sub(r"[secret\1]", text) if "[secret" in text else text

    def _leading_fragment(self, text: str) -> int:
        for pattern in self.patterns:
            for size in range(len(pattern) - 1, _MIN_FRAGMENT - 1, -1):
                if text.startswith(pattern[-size:]):
                    return size
        return 0

    def trailing_fragment(self, text: str) -> int:
        """How many characters at the end of `text` could be the start of a value."""
        longest = 0
        for pattern in self.patterns:
            for size in range(min(len(pattern) - 1, len(text)), longest, -1):
                if text.endswith(pattern[:size]):
                    longest = size
                    break
        return longest

    def split(self, text: str) -> int:
        """Where `text` can be cut so that no value, whole or begun, crosses the cut."""
        cut = min(len(text) - self.trailing_fragment(text), diff_start(text))
        if found := self._finder(text):
            for match in found.finditer(text):
                if match.start() < cut < match.end():
                    return match.start()
        return cut

    def _finder(self, text: str) -> re.Pattern[str] | None:
        """Matches the values `text` holds, if any.

        Text rarely has one, and looking for each in turn is far quicker than a
        regex of them all.
        """
        present = [pattern for pattern in self.patterns if pattern in text]
        return re.compile("|".join(map(re.escape, present))) if present else None

    def mask(self, data: bytes) -> bytes:
        """`data` with the values overwritten, every other byte where it was."""
        if found := self._bytes_finder(data):
            data = found.sub(lambda match: _mask(self._byte_names[match[0]], len(match[0])), data)
        return _DIFF_VALUE_BYTES.sub(
            lambda match: match[1] + _mask(_DIFF_NAME, len(match[2])), data
        )

    @cached_property
    def _byte_names(self) -> dict[bytes, str]:
        return {pattern.encode(): name for pattern, name in self.names.items()}

    def _bytes_finder(self, data, start: int = 0) -> re.Pattern[bytes] | None:
        present = [pattern for pattern in self._byte_names if data.find(pattern, start) >= 0]
        present.sort(key=len, reverse=True)
        return re.compile(b"|".join(map(re.escape, present))) if present else None

    def scrub_file(self, path: Path, start: int = 0) -> int:
        """Overwrite the values in a file, keeping every byte offset.

        Returns where to `start` the next time, if more is added.

        A reader may be partway through the file and a background process may
        still be appending to it, so nothing moves and nothing is truncated.
        """
        with path.open("r+b") as file:
            size = file.seek(0, 2)
            if size <= start:
                return size
            with mmap.mmap(file.fileno(), 0) as data:
                # Back to where a value cut off by the last call's end could begin.
                start = max(0, start - self._reach)
                if (found := data.find(_DIFF_NAME.encode(), max(0, start - MAX_LENGTH))) >= 0:
                    # The rest of one that was still being printed last time comes first.
                    for unfinished in (_DIFF_REST_BYTES, _DIFF_VALUE_BYTES):
                        for match in list(unfinished.finditer(data, max(0, found - 8))):
                            size_found = len(match[2])
                            data[match.start(2) : match.end(2)] = _mask(_DIFF_NAME, size_found)
                if finder := self._bytes_finder(data, start):
                    for match in list(finder.finditer(data, start)):
                        data[match.start() : match.end()] = _mask(
                            self._byte_names[match[0]], len(match[0])
                        )
                # One that may still be being printed: its rest is known by this label alone.
                label = max(0, data.rfind(b"[secret:"))
                if _DIFF_LAST_BYTES.match(data, label):
                    return label
            return size


def diff_start(text: str) -> int:
    """Where an unfinished `DIRENV_DIFF` at the end of `text` begins; its length if none."""
    if match := _DIFF_TAIL.search(text):
        return match.start()
    for size in range(len(_DIFF_NAME) - 1, 0, -1):
        if text.endswith(_DIFF_NAME[:size]):
            return len(text) - size
    return len(text)


def _mask(name: str, length: int) -> bytes:
    """A label of exactly `length` bytes; `redact` drops the padding again."""
    label = f"[secret:{name}" if length > len(f"[secret:{name}") else "[secret"
    return f"{label.ljust(length - 1, '*')}]".encode() if length > len(label) else b"*" * length


class StreamRedactor:
    """Redacts text that arrives in pieces, holding back what may be half a value."""

    def __init__(self, redactor: Redactor, *, cut: bool = False) -> None:
        self._redactor = redactor
        self._held = ""
        # Whether the first piece may start partway through a value.
        self._cut = cut

    def feed(self, text: str) -> str:
        text = self._held + text
        size = self._redactor.split(text)
        self._held = text[size:]
        shown = self._redactor.redact(text[:size], cut=self._cut)
        self._cut = self._cut and not size
        return shown

    def finish(self) -> str:
        """What was held back, unless it is long enough to give part of a value away."""
        held, self._held = self._redactor.redact(self._held, cut=self._cut), ""
        size = self._redactor.trailing_fragment(held)
        return held if size < _MIN_FRAGMENT else held[: len(held) - size] + "[secret]"


class SecretStore:
    """The secrets one pcode process holds."""

    def __init__(self) -> None:
        self._secrets: dict[str, Secret] = {}
        # Every value ever shared: a replaced or forgotten one may still turn up in output.
        self._seen: dict[tuple[str, str], None] = {}
        self._redactor = Redactor(())
        self._lock = threading.Lock()
        # Whether it was told what this process inherited.
        self._observing = False

    def get(self, name: str) -> Secret | None:
        return self._secrets.get(name)

    def all(self) -> list[Secret]:
        return sorted(self._secrets.values(), key=lambda secret: secret.name)

    def put(self, secret: Secret) -> None:
        self._secrets[secret.name] = secret
        with self._lock:
            if (secret.name, secret.value) not in self._seen:
                self._seen = {**self._seen, (secret.name, secret.value): None}
                self._redactor = Redactor(self._seen)

    def observe(self, values: Iterable[tuple[str, str]]) -> None:
        """Hide values nobody shared: commands and requests can't ask for these here."""
        pairs = dict.fromkeys(values)
        with self._lock:  # Commands started together observe from threads.
            self._observing = True
            # One value under two names keeps its first label.
            if not pairs.keys() <= self._seen.keys():
                self._seen = {**self._seen, **pairs}
                self._redactor = Redactor(self._seen)

    def forget(self, name: str) -> bool:
        return self._secrets.pop(name, None) is not None

    def clear(self) -> None:
        self.__init__()

    @property
    def active(self) -> bool:
        """Whether there is anything to redact."""
        return self._observing or bool(self._seen)

    @property
    def redactor(self) -> Redactor:
        return self._redactor

    def redact(self, text: str, *, cut: bool = False) -> str:
        return self._redactor.redact(text, cut=cut)

    def command_values(self, names: Iterable[str]) -> dict[str, str]:
        """The environment for a command that asked for `names`."""
        values = {}
        for name in names:
            secret = self._secrets.get(name)
            if secret is None:
                known = ", ".join(s.name for s in self.all() if s.commands) or "none"
                raise ValueError(
                    f"No secret named {name!r} is shared with this session (available to "
                    f"commands: {known}). Ask for it with request_secret."
                )
            if not secret.commands:
                raise ValueError(
                    f"{name} was shared only for {secret.uses()}, not for commands. Use "
                    "secret_request, or call request_secret without hosts to ask for more."
                )
            values[name] = secret.value
        return values


STORE = SecretStore()


def scrub_log(path: Path, names: Iterable[str], env: Mapping[str, str]) -> Callable[[], None]:
    """For the job supervisor: clean its log of the values it was given.

    Returns what does it again, for processes that outlive the command.
    """
    from pcode.inherited_secrets import secret_part

    values = [(name, env[name]) for name in names if env.get(name)]
    # A URL's password is printed without the URL too.
    values += [(name, part) for name, value in values if (part := secret_part(name, value))]
    redactor = Redactor((name, v) for name, v in values if len(v.strip()) >= MIN_LENGTH)
    done = redactor.scrub_file(path)

    def again() -> None:
        nonlocal done
        done = redactor.scrub_file(path, done)

    return again
