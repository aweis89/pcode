"""Files on this Mac that a session's answers show, for `pcode mobile`.

An answer names a picture, a clip or a page by its path, which a phone can't open. So each
finished answer says what its files are (`media`), and the phone asks for them in pieces.

A phone only gets what an answer of the session it has open shows (`AnswerFiles`), and
only files of the kinds an answer can show, judged by their real name once links are
followed. Its token can already do more than that, by sending a message; this keeps a
mistake here from turning into a way to read any file.
"""

from __future__ import annotations

import base64
import contextlib
import html
import logging
import os
import re
import stat
from collections.abc import Iterable, Iterator
from pathlib import Path
from urllib.parse import unquote

from pcode import mac_privacy

logger = logging.getLogger(__name__)

# Enough for a few minutes of screen recording. Attached files have a lower limit, since
# those are held in memory until they are whole.
MAX_FILE_BYTES = 100_000_000
# What one answer to the phone carries, so pings get through between them.
PIECE_BYTES = 192 * 1024
# As `MediaKind.swift` has them, without the ones only Quick Look on a Mac can show.
PICTURES = {
    ".png", ".jpg", ".jpeg", ".gif", ".webp", ".heic", ".heif", ".avif", ".tiff", ".tif", ".bmp",
    ".svg",
}  # fmt: skip
CLIPS = {".mp4", ".m4v", ".mov"}
SOUNDS = {".mp3", ".m4a", ".aac", ".wav", ".aif", ".aiff", ".flac", ".caf"}
PAGES = {".html", ".htm"}
KINDS = PICTURES | CLIPS | SOUNDS | PAGES | {".pdf"}
# How much of a file is read to learn its size or title.
_HEAD_BYTES = 256 * 1024
# iCloud has it and this Mac doesn't: reading it would wait for a download.
_DATALESS = 0x40000000

# `MediaReference.swift` has the same two, tested against the same cases
# (`tests/data/media_cases.json`).
_CODE = re.compile(r"(?<!`)(`+)(?!`)(.+?)(?<!`)\1(?!`)")
_IMAGE = re.compile(
    r"(?<!\\)!\[(?:[^\[\]\\]|\\.|\[[^\[\]]*\])*\]"
    r"""\([ \t]*(?:<([^<>]+)>|([^\s<>()]+(?:\([^\s()]*\)[^\s()]*)*))"""
    r"""(?:[ \t]+(?:"[^"]*"|'[^']*'))?[ \t]*\)"""
)


def shown_files(markdown: str) -> list[str]:
    """The files on this Mac that `markdown` shows, as it writes them: each
    `![caption](/path)`, and the sides of each `compare` block."""
    if "![" not in markdown and "compare" not in markdown.lower():
        return []
    found: dict[str, None] = {}
    fence, language, is_quoted = "", "", False
    for line in markdown.split("\n"):
        text = line.strip()
        in_quote = text.startswith(">")
        while text.startswith(">"):
            text = text[1:].lstrip()
        if fence and not (is_quoted and not in_quote):
            if text.startswith(fence) and not text.strip(fence[0]):
                fence = ""
            elif language == "compare" and (path := _side(text)):
                found[path] = None
            continue
        fence = ""
        if text.startswith("~~~") or (text.startswith("```") and "`" not in text.lstrip("`")):
            fence = text[: len(text) - len(text.lstrip(text[0]))]
            language = (text[len(fence) :].split() or [""])[0].lower()
            is_quoted = in_quote
            continue
        # As many characters as before, so nothing next to it joins up.
        text = _CODE.sub(lambda code: " " * len(code[0]), text)
        for image in _IMAGE.finditer(text):
            path = image[1] or image[2]
            if _is_local(path):
                found[path] = None
    return list(found)


def _is_local(path: str) -> bool:
    return path.startswith(("/", "~/", "file:///")) and not path.startswith("//")


def _side(line: str) -> str | None:
    """The file one side of a `compare` block names, as `ComparisonSpec` reads it."""
    label, colon, rest = line.partition(":")
    if not colon or not 0 < len(label.strip()) <= 40:
        return None
    # A bar starts the note about the picture, but may also be in the file's own name.
    ends = [index for index, character in enumerate(rest) if character == "|"]
    for end in [*ends, len(rest)]:
        path = rest[:end].strip(' \t<>"')
        if path.startswith(("/", "~/")) and Path(path).suffix.lower() in PICTURES | CLIPS:
            return path
    return None


class FileRefused(Exception):
    """Why the phone doesn't get a file, for it to show. `is_final` when trying again
    can't help."""

    def __init__(self, message: str, *, is_final: bool = False) -> None:
        super().__init__(message)
        self.is_final = is_final


def _location(name: str) -> Path:
    """Where the file is that an answer calls `name`."""
    name = name.removeprefix("file://")
    path = Path(name)
    if "%" in name and not os.path.lexists(path):
        path = Path(unquote(name))
    return path.expanduser() if name.startswith("~/") else path


# Guarded folders this process was let into, so each piece doesn't ask again.
_readable: set[str] = set()


def _check_privacy(real: Path) -> None:
    """Refuse a file in a folder macOS keeps this service from, where reading would hang."""
    folder = mac_privacy.guarded(real)
    if folder is None or folder in _readable:
        return
    if mac_privacy.access(Path.home() / folder) != mac_privacy.READABLE:
        raise FileRefused(
            f"macOS doesn't let pcode's phone service read your {folder} folder. Allow it on your "
            "Mac, then try again."
        )
    _readable.add(folder)


@contextlib.contextmanager
def _opened(name: str) -> Iterator[tuple[int, Path, os.stat_result]]:
    """The file an answer calls `name`: open, its real path, and what the system says of it."""
    try:
        path = _location(name)
        if not path.is_absolute():
            raise FileRefused("pcode can't tell where this file is.", is_final=True)
        real = path.resolve(strict=True)
    except OSError, RuntimeError, ValueError:
        raise FileRefused("This file is no longer on your Mac.") from None
    # The real one: a link called a.png can lead to anything.
    if real.suffix.lower() not in KINDS:
        raise FileRefused("This kind of file can't be shown here.", is_final=True)
    _check_privacy(real)
    try:
        # Without waiting for the other end of a pipe, nor following a link put there since.
        file = os.open(real, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW | os.O_CLOEXEC)
    except OSError:
        raise FileRefused("Your Mac could not read this file.") from None
    try:
        info = os.fstat(file)
        if not stat.S_ISREG(info.st_mode):
            raise FileRefused("This kind of file can't be shown here.", is_final=True)
        if getattr(info, "st_flags", 0) & _DATALESS:
            raise FileRefused("This file is in iCloud and not on your Mac.")
        if info.st_size == 0:
            raise FileRefused("This file is empty.")
        if info.st_size > MAX_FILE_BYTES:
            limit = MAX_FILE_BYTES // 1_000_000
            raise FileRefused(f"This file is over {limit} MB. Open it on your Mac.", is_final=True)
        yield file, real, info
    finally:
        os.close(file)


def _stamp(info: os.stat_result) -> str:
    """Changes when the file does."""
    return f"{info.st_mtime_ns}-{info.st_size}"


def describe(name: str) -> dict:
    """What the phone needs to know of a file before it has it: one entry of `media`."""
    try:
        with _opened(name) as (file, real, info):
            entry = {"path": name, "bytes": info.st_size, "stamp": _stamp(info)}
            head = os.pread(file, _HEAD_BYTES, 0)
            if real.suffix.lower() in PAGES:
                if title := page_title(head):
                    entry["title"] = title
            elif size := picture_size(head):
                entry["width"], entry["height"] = size
            return entry
    except FileRefused as refused:
        entry = {"path": name, "missing": str(refused)}
        return entry | {"refused": True} if refused.is_final else entry
    except Exception:
        # One odd file must not cost the phone the conversation.
        logger.exception("Could not look at a file an answer shows")
        return {"path": name, "missing": "Your Mac could not read this file."}


def describe_all(names: Iterable[str]) -> dict[str, dict]:
    return {name: describe(name) for name in names}


class AnswerFiles:
    """What the answers of the session a phone has open show."""

    def __init__(self, session: str) -> None:
        self.session = session
        self._names: set[str] = set()
        self._taken: set[str] = set()

    def take(self, rows: list[dict]) -> list[tuple[dict, list[str]]]:
        """The answers among `rows` that finished since the last call and show files, with
        their names. The phone may ask for those from now on."""
        found = []
        for row in rows:
            if row["kind"] != "answer" or row.get("state") != "done" or row["id"] in self._taken:
                continue
            self._taken.add(row["id"])
            if names := shown_files(row["text"]):
                self._names.update(names)
                found.append((row, names))
        return found

    def answer(self, message: dict) -> dict:
        """The piece of a file the phone's `message` asks for, or why it can't have it."""
        name, stamp = str(message.get("path", "")), str(message.get("stamp", ""))
        offset = message.get("offset", 0)
        if message.get("session") != self.session or name not in self._names:
            return {"error": "No answer in this session shows this file."}
        try:
            with _opened(name) as (file, _, info):
                size = info.st_size
                if _stamp(info) == stamp:
                    if type(offset) is not int or not 0 <= offset < size:
                        return {"error": "This part of the file doesn't exist."}
                    data = os.pread(file, PIECE_BYTES, offset)
                    # Written to as it was read, it could be half of each.
                    if _stamp(os.fstat(file)) == stamp:
                        return {"error": "", "data": base64.b64encode(data).decode(), "bytes": size}
        except FileRefused as refused:
            return {"error": str(refused)}
        except OSError:
            logger.exception("Could not read a file an answer shows")
            return {"error": "Your Mac could not read this file."}
        return {"error": "This file has changed on your Mac.", "media": describe(name)}


# What their headers say of them


def page_title(head: bytes) -> str:
    found = re.search(r"<title[^>]*>(.*?)</title", head.decode(errors="replace"), re.I | re.S)
    return " ".join(html.unescape(found[1]).split())[:120] if found else ""


def picture_size(head: bytes) -> tuple[int, int] | None:
    """The width and height a picture is shown at, from the start of its file; None when
    that doesn't say. HEIC and a few others keep it too deep to be worth finding."""
    size = None
    if head.startswith(b"\x89PNG\r\n\x1a\n") and len(head) >= 24:
        size = _big(head[16:20]), _big(head[20:24])
    elif head.startswith((b"GIF87a", b"GIF89a")) and len(head) >= 10:
        size = _little(head[6:8]), _little(head[8:10])
    elif head.startswith(b"\xff\xd8"):
        size = _jpeg_size(head)
    elif head.startswith(b"RIFF") and head[8:12] == b"WEBP" and len(head) >= 30:
        size = _webp_size(head)
    elif b"<svg" in head[:4096]:
        size = _svg_size(head)
    return size if size and size[0] > 0 and size[1] > 0 else None


def _big(data: bytes) -> int:
    return int.from_bytes(data, "big")


def _little(data: bytes) -> int:
    return int.from_bytes(data, "little")


def _webp_size(head: bytes) -> tuple[int, int] | None:
    match head[12:16]:
        case b"VP8 ":
            return _little(head[26:28]) & 0x3FFF, _little(head[28:30]) & 0x3FFF
        case b"VP8L":
            bits = _little(head[21:25])
            return (bits & 0x3FFF) + 1, (bits >> 14 & 0x3FFF) + 1
        case b"VP8X":
            return _little(head[24:27]) + 1, _little(head[27:30]) + 1
    return None


def _jpeg_size(head: bytes) -> tuple[int, int] | None:
    place, is_sideways = 2, False
    while place + 9 <= len(head) and head[place] == 0xFF:
        marker = head[place + 1]
        if marker == 0xFF:  # Padding.
            place += 1
            continue
        length = _big(head[place + 2 : place + 4])
        if 0xC0 <= marker <= 0xCF and marker not in (0xC4, 0xC8, 0xCC):
            height, width = _big(head[place + 5 : place + 7]), _big(head[place + 7 : place + 9])
            return (height, width) if is_sideways else (width, height)
        if marker == 0xE1:
            is_sideways = is_sideways or _is_sideways(head[place + 4 : place + 2 + length])
        place += 2 + length
    return None


def _is_sideways(exif: bytes) -> bool:
    """Whether a camera held on its side took it, so it is shown turned by a quarter."""
    if not exif.startswith(b"Exif\0\0"):
        return False
    tiff = exif[6:]
    read = _little if tiff.startswith(b"II") else _big
    start = read(tiff[4:8])
    for index in range(read(tiff[start : start + 2])):
        field = tiff[start + 2 + 12 * index :][:12]
        if len(field) < 12:
            return False
        if read(field[:2]) == 0x0112:
            return 5 <= read(field[8:10]) <= 8
    return False


def _svg_size(head: bytes) -> tuple[int, int] | None:
    tag = re.search(r"<svg\b[^>]*>", head.decode(errors="replace"))
    if tag is None:
        return None
    sides = [
        re.search(rf"""\s{side}\s*=\s*["']\s*([\d.]+)(?:px)?\s*["']""", tag[0])
        for side in ("width", "height")
    ]
    box = re.search(
        r"""\sviewBox\s*=\s*["']\s*[-\d.]+[\s,]+[-\d.]+[\s,]+([\d.]+)[\s,]+([\d.]+)\s*["']""",
        tag[0],
    )
    try:
        if all(sides):
            width, height = (float(side[1]) for side in sides)
        elif box:
            width, height = float(box[1]), float(box[2])
        else:
            return None
    except ValueError:
        return None
    return round(width), round(height)
