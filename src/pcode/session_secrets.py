"""Secrets the user shared with this session, and keeping their values from the model.

Values live only in this process's memory: nothing here writes them to disk, and
a restarted session asks again. The model works with names. A shared secret is
usable in one of two ways, which the user sees before typing it:

- by commands: `shell(secrets=[NAME])` puts it in that one command's environment;
- by hosts: only `secret_request` can use it, and only towards those hosts, so no
  command ever holds the value.

`redact` swaps every value (and its common encodings) for `[secret:NAME]`. That
stops a value from being printed by accident. It can't stop a command that was
given a secret from transforming it on purpose or sending it somewhere.

The job supervisor imports this module too, so keep its imports to the standard library.
"""

from __future__ import annotations

import base64
import json
import mmap
import re
from collections.abc import Iterable, Mapping
from dataclasses import dataclass
from pathlib import Path
from urllib.parse import quote, quote_plus

# Shorter values would match ordinary text everywhere.
MIN_LENGTH = 8
# A multi-line value's lines are matched one by one too, when long enough to be distinctive.
_MIN_LINE = 16
# A piece of a value at the edge of a cut-off read shorter than this is left alone.
_MIN_FRAGMENT = 4
_PADDED = re.compile(r"\[secret:([A-Za-z_][A-Za-z0-9_]*)\*+\]")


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
        self._regex = re.compile("|".join(map(re.escape, self.patterns)) or r"(?!)")

    def redact(self, text: str, *, cut: bool = False) -> str:
        """`text` without the values; `cut` when its start was cut off, perhaps mid-value."""
        if not self.patterns:
            return text
        if cut and (size := self._leading_fragment(text)):
            text = "[secret]" + text[size:]
        text = self._regex.sub(lambda match: f"[secret:{self.names[match[0]]}]", text)
        return _PADDED.sub(r"[secret:\1]", text) if "[secret:" in text else text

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

    def scrub_file(self, path: Path) -> None:
        """Overwrite the values in a file, keeping every byte offset.

        A reader may be partway through the file and a background process may
        still be appending to it, so nothing moves and nothing is truncated.
        """
        if not self.patterns:
            return
        names = {pattern.encode(): name for pattern, name in self.names.items()}
        ordered = sorted(names, key=len, reverse=True)
        regex = re.compile(b"|".join(map(re.escape, ordered)))
        with path.open("r+b") as file:
            if not file.seek(0, 2):
                return
            with mmap.mmap(file.fileno(), 0) as data:
                for start, end in [match.span() for match in regex.finditer(data)]:
                    data[start:end] = _mask(names[data[start:end]], end - start)


def _mask(name: str, length: int) -> bytes:
    """A label of exactly `length` bytes; `redact` drops the padding again."""
    stars = length - len(f"[secret:{name}]")
    return b"*" * length if stars < 0 else f"[secret:{name}{'*' * stars}]".encode()


class StreamRedactor:
    """Redacts text that arrives in pieces, holding back what may be half a value."""

    def __init__(self, redactor: Redactor) -> None:
        self._redactor = redactor
        self._held = ""

    def feed(self, text: str) -> str:
        text = self._redactor.redact(self._held + text)
        size = self._redactor.trailing_fragment(text)
        self._held = text[len(text) - size :]
        return text[: len(text) - size]

    def finish(self) -> str:
        """What was held back, unless it is long enough to give part of a value away."""
        held, self._held = self._held, ""
        return held if len(held) < _MIN_FRAGMENT else "[secret]"


class SecretStore:
    """The secrets one pcode process holds."""

    def __init__(self) -> None:
        self._secrets: dict[str, Secret] = {}
        # Every value ever shared: a replaced or forgotten one may still turn up in output.
        self._seen: dict[tuple[str, str], None] = {}
        self._redactor = Redactor(())

    def get(self, name: str) -> Secret | None:
        return self._secrets.get(name)

    def all(self) -> list[Secret]:
        return sorted(self._secrets.values(), key=lambda secret: secret.name)

    def put(self, secret: Secret) -> None:
        self._secrets[secret.name] = secret
        if (secret.name, secret.value) not in self._seen:
            self._seen[secret.name, secret.value] = None
            self._redactor = Redactor(self._seen)

    def forget(self, name: str) -> bool:
        return self._secrets.pop(name, None) is not None

    def clear(self) -> None:
        self.__init__()

    @property
    def active(self) -> bool:
        """Whether there is anything to redact."""
        return bool(self._seen)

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


def scrub_log(path: Path, names: Iterable[str], env: Mapping[str, str]) -> None:
    """For the job supervisor: clean a finished job's log of the values it was given."""
    Redactor((name, env[name]) for name in names if env.get(name)).scrub_file(path)
