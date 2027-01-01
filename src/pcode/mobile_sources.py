"""The project's source files that a session's conversation names, for `pcode mobile`.

An answer says `gateway.py:342`, and a step "Read gateway.py". The Mac finds which files
those are, so the phone only offers to open what is there, and sends a file once it is tapped.

A phone only gets files the open session names, in the session's own folders once links are
followed, and none that look like they hold a secret. As with the files an answer shows
(`pcode.mobile_files`), it could do more by sending a message; this keeps a mistake here
from turning into a way to read any file.

A row's `sources` are each `text` in it that names one:

    {"text": str, "path": str, "line": int, "end": int, "at": seconds}   # "line" and "end" when
                                                        # it says; "at" is when it was said

The phone asks for a `source` by that `path`, without a `stamp` or with the one of a copy it
kept, then for the next piece once it has the one before. An answer's own `source` has "stamp",
"name" (the path to show), "modified" (seconds), "moved" when its worktree is gone and this is
the main checkout's, "same" when the copy still does, "changed" when the file did since the piece
before, and with the last piece "colors" (`code_colors.packed`).
"""

from __future__ import annotations

import asyncio
import base64
import fcntl
import logging
import os
import re
import subprocess
import sys
import time
from collections.abc import Callable, Iterable, Iterator
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, field
from pathlib import Path
from typing import NamedTuple
from urllib.parse import unquote

from pcode import code_colors, session_changes
from pcode.compare_block import PAGES
from pcode.gateway import inert_git
from pcode.mobile_files import (
    KINDS,
    PIECE_BYTES,
    FileRefused,
    location,
    may_read,
    opened_file,
    stamp_of,
)
from pcode.mobile_sessions import Found
from pcode.mobile_transcript import Transcript

logger = logging.getLogger(__name__)

# More is no use to read on a phone, and takes it long to color.
MAX_SOURCE_BYTES = 2_000_000
# In one answer. Each costs a look at the disk.
MAX_REFERENCES = 100
# A project with more is searched by whole path only.
_MAX_INDEXED = 200_000
# How long a conversation waits for its links.
_FIND_SECONDS = 5.0

# Nobody writes longer ones, and the time to search one grows with its square.
_MAX_LINE = 2_000
_MAX_TEXT = 100_000
# A longer number is no line, and may not fit the ones a phone counts with.
_MAX_LINE_NUMBER = 9_999_999
# How long the list of a project's files is good for, when a name isn't on it.
_INDEX_SECONDS = 10.0

# Apart from the threads that send files, so a disk that never answers holds up none of those.
_finders = ThreadPoolExecutor(2, thread_name_prefix="sources")

_FENCE = re.compile(r"[ \t>]*(`{3,}|~{3,})(.*)")
_LINK = re.compile(r"(!?)\[(?:[^\[\]\\]|\\.)*\]\([ \t]*(?:<([^<>\n]+)>|([^\s<>()]+))[^()\n]*\)")
_URL = re.compile(r"\b[a-z][a-z0-9+.-]*://\S+", re.I)
_LINES = r"(?::L?(\d+)(?:[-–]L?(\d+)|(?::\d+))?|\#L(\d+)(?:-L?(\d+))?)?"  # noqa: RUF001
_NAMED = re.compile(r"(?<![\w/.~@+-])((?:~?/)?(?:[\w.@+-]+/)*[\w.@+-]*\w)" + _LINES)
_TARGET = re.compile(r"(.+?)" + _LINES)
# Files known by a name without a dot. Any other such word is only a word.
_PLAIN_NAMES = {"Makefile", "Dockerfile", "Justfile", "Procfile", "Gemfile", "Rakefile"}
# Also what merely may: nobody misses one of these on a phone.
_SECRET = re.compile(
    r"(.*\.)?env(?!\.(example|sample|template)$)(\..+)?|\.envrc.*|\.dev\.vars.*|\.netrc|\.npmrc"
    r"|\.pypirc|\.pgpass|\.git-credentials|\.vault-token|id_(rsa|dsa|ecdsa|ed25519).*|kubeconfig.*"
    r"|.*\.(pem|key|p12|pfx|jks|keystore)|.*\.(tfvars|tfstate)(\..+)?|service[-_]?account.*\.json"
    r"|(.*[-_])?credentials(\.\w+)?|auth\.json|secrets?\.(ya?ml|json|toml|ini|env|txt)",
    re.I,
)
_SECRET_FOLDERS = {".git", ".ssh", ".aws", ".kube", ".docker", ".gnupg"}


class Reference(NamedTuple):
    """A file as the conversation names it."""

    # What is tapped: the words themselves, or where a link in them leads.
    text: str
    path: str
    line: int | None = None
    end: int | None = None


def _reference(match: re.Match) -> Reference:
    path, line, end, hash_line, hash_end = match.groups()
    first, last = int(line or hash_line or 0), int(end or hash_end or 0)
    if not 0 < first <= _MAX_LINE_NUMBER:
        return Reference(match[0], path)
    return Reference(match[0], path, first, last if 0 < last <= _MAX_LINE_NUMBER else None)


def _prose(markdown: str) -> Iterator[str]:
    """The lines outside code blocks."""
    fence = ""
    for line in markdown.splitlines():
        mark = _FENCE.match(line)
        if fence:
            if mark and mark[1].startswith(fence) and not mark[2].strip():
                fence = ""
        elif mark and not (mark[1][0] == "`" and "`" in mark[2]):
            fence = mark[1]
        else:
            yield line


def references(markdown: str) -> list[Reference]:
    """What could be a file in an answer, outside its code blocks and pictures."""
    found: list[Reference] = []

    def link(match: re.Match) -> str:
        target = match[2] or match[3]
        if not match[1] and not _URL.match(target) and (named := _TARGET.fullmatch(target)):
            found.append(_reference(named))
        return " "

    for line in _prose(markdown[:_MAX_TEXT]):
        for match in _NAMED.finditer(_URL.sub(" ", _LINK.sub(link, line[:_MAX_LINE]))):
            path = match[1]
            if "/" in path or "." in path or path in _PLAIN_NAMES:
                found.append(_reference(match))
    return list(dict.fromkeys(found))[:MAX_REFERENCES]


@dataclass
class _Folders:
    """Where a session's files are."""

    # Those there are, the likeliest first.
    places: list[Path] = field(default_factory=list)
    # Worktrees that are gone, and the checkout their work went to.
    gone: list[tuple[Path, Path]] = field(default_factory=list)
    # What was changed in worktrees that are still there, which others may not have yet.
    changed: list[tuple[Path, set[str]]] = field(default_factory=list)
    # The session's own folder is gone, so what it called by a short path is somewhere else.
    is_lost: bool = False

    @classmethod
    def of(cls, found: Found) -> _Folders:
        folders = cls()
        if found.info is not None:
            workspace = Path(found.info.workspace)
            project = Path(found.info.project or workspace)
        elif found.entry is not None:
            workspace = project = Path(found.entry.workspace)
        else:
            return folders
        wanted = [workspace]
        if not workspace.is_dir():
            folders.is_lost = True
            folders.gone.append((workspace, project))
        data = session_changes.load(found.directory) or {} if found.info is not None else {}
        for tree in [data, *(data.get("worktrees") or [])]:
            if "root" not in tree:
                continue
            root, main = Path(tree["root"]), Path(tree["main"])
            if tree.get("gone") or not root.is_dir():
                folders.gone.append((root, main))
            else:
                folders.changed.append((root, {file["path"] for file in tree.get("files") or ()}))
                wanted.append(root)
            wanted.append(main)
        home = Path.home().resolve()
        above = [folder for folder in (home, *home.parents) if folder.exists()]
        for folder in dict.fromkeys([*wanted, project]):
            # Of a session in the home folder itself, everything would be its own.
            if folder.is_dir() and not any(map(folder.samefile, above)):
                folders.places.append(folder)
        return folders

    def may_hold(self, name: str) -> bool:
        """Whether the absolute path `name` is in one of them as it is written. Anywhere else can
        be a disk that never answers, so this doesn't look."""
        path = os.path.normpath(os.path.expanduser(unquote(name.removeprefix("file://"))))
        roots = [root for root, _ in self.gone] + self.places
        return any(
            Path(path).is_relative_to(each) for root in roots for each in (root, root.resolve())
        )

    def holds(self, real: Path) -> bool:
        # The same folder can be written in another case.
        return any(
            real.is_relative_to(place.resolve()) or any(map(place.samefile, real.parents))
            for place in self.places
        )

    def allow(self, real: Path) -> bool:
        """Whether a phone may have the file at `real`, which has no links in it."""
        if any(part.casefold() in _SECRET_FOLDERS for part in real.parts):
            return False
        # Pictures, clips and the like are shown, not read. A page or a drawing has a source.
        if _SECRET.fullmatch(real.name) or real.suffix.lower() in KINDS - PAGES - {".svg"}:
            return False
        return self.holds(real)

    def name(self, path: Path) -> str:
        """`path` from the folder it is in, for people."""
        inside = [path.relative_to(each) for each in self.places if path.is_relative_to(each)]
        return min(map(str, inside), key=len, default=str(path))


@dataclass(frozen=True)
class _Source:
    path: Path
    real: Path
    # Its worktree is gone, so this is the main checkout's.
    moved: bool


def named_in(row: dict, target: tuple[str, int | None, int | None] | None) -> list[Reference]:
    """What could be a file in a finished `row`: of a step, its `target`."""
    if row.get("state") != "done":
        return []
    if row["kind"] == "answer":
        return references(row["text"])
    return [Reference(target[0], *target)] if target else []


def _listed(place: Path) -> dict[str, list[str]]:
    """The files in `place` that Git doesn't ignore, by their last part."""
    index: dict[str, list[str]] = {}
    try:
        listing = inert_git(
            place, "ls-files", "-z", "--cached", "--others", "--exclude-standard", timeout=3
        )
    except subprocess.SubprocessError, UnicodeDecodeError:
        return index
    names = set(listing.split("\0"))
    for name in names if len(names) <= _MAX_INDEXED else ():
        index.setdefault(name.rpartition("/")[2], []).append(name)
    return index


def _path_of(file: int, known: Path) -> Path:
    """Where the open `file` is, as the disk spells it."""
    if sys.platform != "darwin":
        return known.resolve()
    return Path(os.fsdecode(fcntl.fcntl(file, fcntl.F_GETPATH, bytes(1024)).rstrip(b"\0")))


class SourceFiles:
    """The files the open session's conversation names. `find` and `answer` block, and can be
    called from any thread."""

    def __init__(self, session: str, find: Callable[[str], Found]) -> None:
        self.session = session
        self._find_session = find
        self._names: set[str] = set()
        # Paths by their last part, of the folder they were listed in.
        self._index: tuple[Path, dict[str, list[str]]] | None = None
        self._indexed = 0.0
        # Looking took too long once, and would again.
        self._is_stuck = False

    async def name(self, transcript: Transcript, rows: list[dict] | None = None) -> None:
        """Say in each of `rows`, or all of them, which files its words name."""
        rows = transcript.rows if rows is None else rows
        targets, times = transcript.targets, transcript.times
        # As they are now: the thread must not see them change.
        wanted = [
            (dict(row), targets.get(row["id"]), times.get(row["id"]))
            for row in rows
            if "sources" not in row
            and row.get("state") == "done"
            and (row["kind"] == "answer" or row["id"] in targets)
        ]
        if not wanted or self._is_stuck:
            return

        def look() -> dict[str, list]:
            return self.find((row["id"], named_in(row, target), at) for row, target, at in wanted)

        try:
            finding = asyncio.get_running_loop().run_in_executor(_finders, look)
            sources = await asyncio.wait_for(finding, _FIND_SECONDS)
        except TimeoutError:
            logger.warning("Looking for the files a conversation names took too long")
            self._is_stuck = True
            return
        except Exception:
            # An odd name or a slow disk must not cost the phone the conversation.
            logger.exception("Could not look for the files a conversation names")
            return
        for row in rows:
            if row["id"] in sources:
                row["sources"] = sources[row["id"]]

    def find(self, rows: Iterable[tuple[str, list[Reference], float | None]]) -> dict[str, list]:
        """The `sources` of each row that names any: those of its references that are files.
        The phone may ask for them from now on."""
        folders = _Folders.of(self._find_session(self.session))
        if not folders.places:
            return {}
        known: dict[str, bool] = {}
        found = {}
        for row, named, at in rows:
            sources = []
            for each in named:
                if each.path not in known:
                    known[each.path] = self._source(each.path, folders) is not None
                if known[each.path]:
                    values = {"text": each.text, "path": each.path, "line": each.line}
                    values |= {"end": each.end, "at": at}
                    sources.append({key: v for key, v in values.items() if v is not None})
            if sources:
                found[row] = sources
        self._names.update(path for path, is_file in known.items() if is_file)
        return found

    def _source(self, name: str, folders: _Folders) -> _Source | None:
        """The file the conversation calls `name`, or None if there is none a phone may have."""
        try:
            if name.startswith(("/", "~", "file:")) and not folders.may_hold(name):
                return None
            path = location(name)
            if path.is_absolute():
                options = [(path, False)]
            else:
                # As Git names it: what a worktree changed is there, whatever else has it too.
                plain = os.path.normpath(path)
                options = [
                    (root / plain, False) for root, names in folders.changed if plain in names
                ]
                options += [(place / path, folders.is_lost) for place in folders.places]
            for option, moved in options:
                if source := self._allowed(option, folders, moved):
                    return source
            if not path.is_absolute() and (only := self._only(path, folders)):
                return self._allowed(only, folders, folders.is_lost)
        except OSError, RuntimeError, ValueError:
            pass  # No name for a file.
        return None

    def _allowed(self, path: Path, folders: _Folders, moved: bool) -> _Source | None:
        for root, main in folders.gone:
            if path.is_relative_to(root):
                path, moved = main / path.relative_to(root), True
        if not path.is_file():
            return None
        real = path.resolve(strict=True)
        if _SECRET.fullmatch(path.name) or not folders.allow(real):
            return None
        return _Source(Path(os.path.normpath(path)), real, moved)

    def _only(self, path: Path, folders: _Folders) -> Path | None:
        """The one file Git doesn't ignore whose path ends in `path`: answers often leave out
        folders."""
        place = folders.places[0]
        # Listing a folder macOS guards would put a question on the Mac nobody asked for.
        if not may_read(place.resolve()):
            return None
        wanted = f"/{path.as_posix()}"

        def ending() -> list[str]:
            if self._index is None or self._index[0] != place:
                return []
            return [
                each for each in self._index[1].get(path.name, ()) if f"/{each}".endswith(wanted)
            ]

        # A new file isn't on the list yet.
        if not (found := ending()) and time.monotonic() > self._indexed + _INDEX_SECONDS:
            self._index, self._indexed = (place, _listed(place)), time.monotonic()
            found = ending()
        return place / found[0] if len(found) == 1 else None

    def answer(self, message: dict) -> dict:
        """The piece of a file the phone's `message` asks for, or why it can't have it.

        It starts without a `stamp`, or with the one of a copy it kept, which then may still
        do. It carries on with the one it was given."""
        name, stamp = str(message.get("path", "")), str(message.get("stamp", ""))
        offset = message.get("offset", 0)
        if message.get("session") != self.session or name not in self._names:
            return {"error": "This session doesn't name this file."}
        folders = _Folders.of(self._find_session(self.session))
        source = self._source(name, folders)
        if source is None:
            return {"error": "This file is no longer on your Mac."}
        try:
            with opened_file(source.real) as (file, info):
                # A folder above it can have become a link since it was looked at.
                if not folders.allow(_path_of(file, source.real)):
                    return {"error": "This file is no longer on your Mac."}
                now, size = stamp_of(info), info.st_size
                about = {
                    "stamp": now,
                    "name": folders.name(source.path),
                    "modified": info.st_mtime,
                    "moved": source.moved,
                }
                if size > MAX_SOURCE_BYTES:
                    limit = MAX_SOURCE_BYTES // 1_000_000
                    return {"error": f"This file is over {limit} MB. Open it on your Mac."}
                if type(offset) is not int or not 0 <= offset <= size:
                    return {"error": "This part of the file doesn't exist."}
                if offset == 0 and stamp == now:
                    return {"error": "", "source": about | {"same": True}}
                if offset > 0 and stamp != now:
                    return {"error": "", "source": about | {"changed": True}}
                data = os.pread(file, PIECE_BYTES, offset)
                is_last = offset + len(data) == size
                whole = os.pread(file, size, 0) if is_last and offset else data
                # Written to as it was read, it could be half of each.
                if stamp_of(os.fstat(file)) != now:
                    return {"error": "", "source": about | {"changed": True}}
        except FileRefused as refused:
            return {"error": str(refused)}
        except OSError:
            logger.exception("Could not read a file a conversation names")
            return {"error": "Your Mac could not read this file."}
        if b"\0" in data:
            return {"error": "This isn't a text file."}
        if is_last:
            text = whole.decode("utf-8", "replace")
            about["colors"] = code_colors.packed(text, code_colors.spans(source.real.name, text))
        encoded = base64.b64encode(data).decode()
        return {"error": "", "data": encoded, "bytes": size, "source": about}
