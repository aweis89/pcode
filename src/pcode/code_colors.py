"""What each part of some code is, for the phone to color: a keyword, a string and so on.

Pygments runs in a process of its own. Its patterns can take forever on the wrong text, and
Python can't interrupt one: in the phone's service, it would hold up every connection.
"""

from __future__ import annotations

import contextlib
import json
import logging
import select
import signal
import subprocess
import sys
import threading
import time
from functools import cache

logger = logging.getLogger(__name__)

# As `CodeKind` in the iPhone app has them, by number.
KINDS = ("keyword", "string", "comment", "number", "type", "function", "property")
# More is no use to read on a phone, and takes long.
MAX_CHARS = 1_000_000
# How long the process waits for more before it ends.
_IDLE_SECONDS = 300
# It ends itself after this long on one text, should nobody be left to stop it.
_LONGEST_SECONDS = 30

# A part of the code: where it starts, its length, and its kind. In characters.
Span = tuple[int, int, int]


class _Painter:
    """The process, started when it is first needed and again after it was stopped."""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._process: subprocess.Popen | None = None

    def spans(self, name: str, text: str, timeout: float) -> list[Span]:
        until = time.monotonic() + timeout
        if not self._lock.acquire(timeout=timeout):
            return []
        try:
            # It can have ended for having nothing to do, just as it is asked.
            for _ in range(2):
                if self._process is None or self._process.poll() is not None:
                    self._process = subprocess.Popen(
                        # Without the working folder on its path, where anything could be.
                        [sys.executable, "-P", "-m", "pcode.code_colors"],
                        stdin=subprocess.PIPE,
                        stdout=subprocess.PIPE,
                        stderr=subprocess.DEVNULL,
                    )
                if (left := until - time.monotonic()) <= 0:
                    return []
                if (answer := self._ask(self._process, name, text, left)) is not None:
                    return [tuple(each) for each in answer]
                self._process.kill()
                self._process.wait()
        except OSError:
            # Code without colors still reads.
            logger.exception("Could not start what colors code")
        finally:
            self._lock.release()
        return []

    def stop(self) -> None:
        with self._lock:
            if self._process is not None:
                self._process.kill()
                self._process.wait()

    def _ask(
        self, process: subprocess.Popen, name: str, text: str, timeout: float
    ) -> list[list[int]] | None:
        late = threading.Timer(timeout, process.kill)
        late.start()
        try:
            process.stdin.write(json.dumps([name, text]).encode() + b"\n")
            process.stdin.flush()
            return json.loads(process.stdout.readline())
        except OSError, ValueError:
            return None
        finally:
            late.cancel()


_painter = _Painter()


def spans(name: str, text: str, timeout: float = 5.0) -> list[Span]:
    """The parts of `text`, in order, as the language that a file called `name` is in has them.
    None for a language nobody knows, or when that takes longer than `timeout` in all."""
    if not text or len(text) > MAX_CHARS or _lexer_name(name) is None:
        return []
    return _painter.spans(name, text, timeout)


def lines(name: str, text: str, timeout: float = 5.0) -> list[list[Span]]:
    """The same for each line of `text`, from where that begins."""
    found = spans(name, text, timeout)
    result: list[list[Span]] = []
    start = index = 0
    for line in text.split("\n"):
        end = start + len(line)
        here = []
        while index < len(found) and found[index][0] < end:
            at, length, kind = found[index]
            first, last = max(at, start), min(at + length, end)
            if last > first:
                here.append((first - start, last - first, kind))
            if at + length > end:
                break  # It goes on in the next line.
            index += 1
        result.append(here)
        start = end + 1
    return result


def packed(text: str, found: list[Span]) -> list[int]:
    """`found` as a phone gets it: for each, how far it is from the end of the one before, its
    length and its kind. In UTF-16 units, as Swift counts."""
    result: list[int] = []
    at = 0
    is_plain = text.isascii()

    def units(part: str) -> int:
        return len(part) if is_plain else len(part.encode("utf-16-le", "surrogatepass")) // 2

    for start, length, kind in found:
        result += (units(text[at:start]), units(text[start : start + length]), kind)
        at = start + length
    return result


# --- In the process

# Files whose name says what they are to people, but not to Pygments.
_SUFFIXES = {
    "jsonc": "json", "json5": "json", "resolved": "json", "ipynb": "json", "webmanifest": "json",
    "plist": "xml", "entitlements": "xml", "storyboard": "xml", "xib": "xml", "svg": "xml",
    "svelte": "html", "astro": "html", "mdx": "markdown", "envrc": "bash", "xcconfig": "ini",
    "env": "bash", "example": "bash", "sql": "sql", "mod": "go", "h": "cpp", "pbxproj": "js",
}  # fmt: skip
_NAMES = {"uv.lock": "toml", "poetry.lock": "toml", "cargo.lock": "toml", "justfile": "make"}


@cache
def _lexer_name(name: str) -> str | None:
    """Which of Pygments' languages a file called `name` is in."""
    from pygments.lexers import find_lexer_class_for_filename

    low = name.rpartition("/")[2].lower()
    known = _NAMES.get(low) or _SUFFIXES.get(low.rpartition(".")[2] if "." in low else "")
    if known:
        return known
    found = find_lexer_class_for_filename(name.rpartition("/")[2])
    if found is None or not found.aliases or found.aliases[0] == "text":
        return None
    return found.aliases[0]


@cache
def _kind(token) -> int | None:
    from pygments.token import Comment, Generic, Keyword, Literal, Name, Operator

    kinds = (
        (Comment.Preproc, "keyword"), (Comment, "comment"),
        (Keyword.Type, "type"), (Keyword.Constant, "number"), (Keyword, "keyword"),
        (Operator.Word, "keyword"),
        (Literal.Number, "number"), (Literal.String.Interpol, None), (Literal, "string"),
        (Name.Class, "type"), (Name.Exception, "type"), (Name.Builtin.Pseudo, "keyword"),
        (Name.Function, "function"), (Name.Builtin, "function"),
        (Name.Constant, "number"), (Name.Tag, "keyword"),
        (Name.Decorator, "property"), (Name.Attribute, "property"), (Name.Property, "property"),
        (Name.Label, "property"), (Name.Entity, "number"),
        (Generic.Heading, "keyword"), (Generic.Subheading, "keyword"),
    )  # fmt: skip
    for family, kind in kinds:
        if token in family:
            return KINDS.index(kind) if kind else None
    return None


def _find(name: str, text: str) -> list[list[int]]:
    from pygments.lexers import get_lexer_by_name

    found: list[list[int]] = []
    for start, token, value in get_lexer_by_name(_lexer_name(name)).get_tokens_unprocessed(text):
        if (kind := _kind(token)) is None or not value.strip():
            continue
        if found and found[-1][2] == kind and found[-1][0] + found[-1][1] == start:
            found[-1][1] += len(value)
        elif not found or start >= found[-1][0] + found[-1][1]:
            found.append([start, len(value), kind])
    return found


def _serve() -> None:
    while select.select([sys.stdin], [], [], _IDLE_SECONDS)[0]:
        if not (line := sys.stdin.buffer.readline()):
            return
        # Not caught, so it also ends a pattern that Python can't interrupt.
        signal.alarm(_LONGEST_SECONDS)
        answer: list[list[int]] = []
        with contextlib.suppress(Exception):  # One odd file is no reason to start again.
            answer = _find(*json.loads(line))
        sys.stdout.write(json.dumps(answer) + "\n")
        sys.stdout.flush()
        signal.alarm(0)


if __name__ == "__main__":
    _serve()
