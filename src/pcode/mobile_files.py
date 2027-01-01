"""Files on this Mac that a session's answers show, for `pcode mobile`.

An answer names a picture, a clip or a page by its path, which a phone can't open. So each
finished answer says what its files are (`media`), and the phone asks for them in pieces.

A phone only gets files shown in answers or Pcode's own pictures pasted into prompts
of the session it has open (`AnswerFiles`), and
only files of the kinds an answer can show, judged by their real name once links are
followed. It can already do more than that, by sending a message; this keeps a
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
import subprocess
import tempfile
import threading
import time
from collections.abc import Iterator
from pathlib import Path
from urllib.parse import unquote

from pcode import compare_block, mac_privacy
from pcode.compare_block import CLIPS, PAGES, PICTURES

logger = logging.getLogger(__name__)

# Enough for a few minutes of screen recording. Attached files have a lower limit, since
# those are held in memory until they are whole.
MAX_FILE_BYTES = 100_000_000
# What one answer to the phone carries, so pings get through between them.
PIECE_BYTES = 192 * 1024
# As `MediaKind.swift` has them, without the ones only Quick Look on a Mac can show.
SOUNDS = {".mp3", ".m4a", ".aac", ".wav", ".aif", ".aiff", ".flac", ".caf"}
KINDS = PICTURES | CLIPS | SOUNDS | PAGES | {".pdf"}
# The longer side of a clip's poster, in pixels: a phone's width.
POSTER_SIDE = 1080
# For each step. Quick Look takes a fraction of one, but never ends on a broken clip.
_POSTER_SECONDS = 3
# How much of a file is read to learn its size or title.
_HEAD_BYTES = 256 * 1024
# Of a picture. More is a mistake, and may not fit the numbers a phone counts with.
_MAX_SIDE = 1_000_000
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
    found: list[str] = []
    fence, is_quoted = "", False
    # The lines of the `compare` block it is in.
    compared: list[str] | None = None

    def end_block() -> None:
        found.extend(side.path for side in compare_block.parse("\n".join(compared or ())) or ())

    lines = markdown.split("\n")
    if "```svg" in markdown and "</svg>" in markdown:
        from markdown_it import MarkdownIt

        from pcode.svg_fence import missing_before

        lines = re.split(r"\r\n?|\n", markdown)
        if (end := missing_before(lines, MarkdownIt().parse(markdown))) is not None:
            lines.insert(end, "```")
    for line in lines:
        text = line.strip()
        in_quote = text.startswith(">")
        while text.startswith(">"):
            text = text[1:].lstrip()
        if fence and (in_quote or not is_quoted):
            if text.startswith(fence) and not text.strip(fence[0]):
                end_block()
                fence, compared = "", None
            elif compared is not None:
                compared.append(text)
            continue
        end_block()
        fence, compared = "", None
        if text.startswith("~~~") or (text.startswith("```") and "`" not in text.lstrip("`")):
            fence = text[: len(text) - len(text.lstrip(text[0]))]
            language = (text[len(fence) :].split() or [""])[0].lower()
            compared, is_quoted = [] if language == "compare" else None, in_quote
            continue
        if "![" not in text:
            continue
        # As many characters as before, so nothing next to it joins up.
        text = _CODE.sub(lambda code: " " * len(code[0]), text)
        paths = (image[1] or image[2] for image in _IMAGE.finditer(text))
        found += (path for path in paths if _is_local(path))
    end_block()
    return list(dict.fromkeys(found))


def _is_local(path: str) -> bool:
    return path.startswith(("/", "~/", "file:///")) and not path.startswith("//")


class FileRefused(Exception):
    """Why the phone doesn't get a file, for it to show. `is_final` when trying again
    can't help."""

    def __init__(self, message: str, *, is_final: bool = False) -> None:
        super().__init__(message)
        self.is_final = is_final


def location(name: str) -> Path:
    """Where the file is that an answer calls `name`."""
    name = name.removeprefix("file://")
    if name.startswith("~/"):
        name = f"{Path.home()}{name[1:]}"
    # Either way of writing a space or the like, but a real `%` first.
    return Path(unquote(name) if "%" in name and not os.path.lexists(name) else name)


# What macOS last said of each guarded folder, and when. One it lets this process into
# stays so; otherwise each file in it would ask again, and wait again.
_answers: dict[str, tuple[str, float]] = {}
_asking = threading.Lock()
_REFUSED_SECONDS = 5.0


def check_privacy(real: Path) -> None:
    """Refuse a file in a folder macOS keeps this service from, where reading would hang."""
    folder = mac_privacy.guarded(real)
    if folder is None:
        return
    with _asking:
        answer, asked = _answers.get(folder, ("", 0.0))
        if answer != mac_privacy.READABLE and time.monotonic() - asked > _REFUSED_SECONDS:
            answer = mac_privacy.access(Path.home() / folder)
            _answers[folder] = answer, time.monotonic()
    if answer != mac_privacy.READABLE:
        raise FileRefused(
            f"macOS doesn't let pcode's phone service read your {folder} folder. Allow it on your "
            "Mac, then try again."
        )


def may_read(real: Path) -> bool:
    """Whether macOS is known to let this service read `real`, without asking anyone."""
    folder = mac_privacy.guarded(real)
    return folder is None or _answers.get(folder, ("", 0.0))[0] == mac_privacy.READABLE


@contextlib.contextmanager
def _opened(name: str) -> Iterator[tuple[int, Path, os.stat_result]]:
    """The file an answer calls `name`: open, its real path, and what the system says of it."""
    try:
        path = location(name)
        if not path.is_absolute():
            raise FileRefused("pcode can't tell where this file is.", is_final=True)
        real = path.resolve(strict=True)
        # A saved paste must still be the file itself, not a link to another picture.
        if path.parent.name == "pastes":
            from pcode.prompt_images import is_paste

            if is_paste(path) and real != path.parent.resolve() / path.name:
                raise FileRefused("This picture is no longer on your Mac.", is_final=True)
    except OSError, RuntimeError, ValueError:
        raise FileRefused("This file is no longer on your Mac.") from None
    # The real one: a link called a.png can lead to anything.
    if real.suffix.lower() not in KINDS:
        raise FileRefused("This kind of file can't be shown here.", is_final=True)
    with opened_file(real) as (file, info):
        if info.st_size == 0:
            raise FileRefused("This file is empty.")
        if info.st_size > MAX_FILE_BYTES:
            limit = MAX_FILE_BYTES // 1_000_000
            raise FileRefused(f"This file is over {limit} MB. Open it on your Mac.", is_final=True)
        yield file, real, info


@contextlib.contextmanager
def opened_file(real: Path) -> Iterator[tuple[int, os.stat_result]]:
    """The regular file at `real`, whose links are followed already, unless opening it would
    hang or download it."""
    check_privacy(real)
    try:
        # Before opening it, which alone would make iCloud fetch it.
        if getattr(os.lstat(real), "st_flags", 0) & _DATALESS:
            raise FileRefused("This file is in iCloud and not on your Mac.")
        # Without waiting for the other end of a pipe, nor following a link put there since.
        file = os.open(real, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW | os.O_CLOEXEC)
    except OSError:
        raise FileRefused("Your Mac could not read this file.") from None
    try:
        info = os.fstat(file)
        if not stat.S_ISREG(info.st_mode):
            raise FileRefused("This kind of file can't be shown here.", is_final=True)
        yield file, info
    finally:
        os.close(file)


def stamp_of(info: os.stat_result) -> str:
    """Changes when the file does."""
    return f"{info.st_mtime_ns}-{info.st_size}"


def describe(name: str) -> dict:
    """What the phone needs to know of a file before it has it: one entry of `media`."""
    try:
        with _opened(name) as (file, real, info):
            entry = {"path": name, "bytes": info.st_size, "stamp": stamp_of(info)}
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


def _poster(real: Path) -> bytes:
    """A frame of the clip at `real` as a JPEG, small enough for one answer to the phone.

    From Quick Look, which comes with macOS and picks a frame that shows something."""
    with tempfile.TemporaryDirectory(prefix="pcode-poster-") as folder:

        def run(*command: str) -> None:
            subprocess.run(command, capture_output=True, timeout=_POSTER_SECONDS, check=True)

        run("/usr/bin/qlmanage", "-t", "-s", str(POSTER_SIDE), "-o", folder, str(real))
        # It can also succeed without a picture.
        frame, poster = next(Path(folder).glob("*.png"), None), Path(folder) / "poster.jpg"
        if frame is None:
            raise FileRefused("This video has no preview.", is_final=True)
        for quality in ("65", "35", "10"):
            options = "-s", "format", "jpeg", "-s", "formatOptions", quality
            run("/usr/bin/sips", *options, str(frame), "--out", str(poster))
            if poster.stat().st_size <= PIECE_BYTES:
                return poster.read_bytes()
    raise FileRefused("This video has no preview.", is_final=True)


class AnswerFiles:
    """What the open session shows in answers and pasted pictures."""

    def __init__(self, session: str) -> None:
        self.session = session
        self._names: set[str] = set()
        self._seen: set[str] = set()

    def take(self, rows: list[dict]) -> list[tuple[dict, list[str]]]:
        """New prompts and finished answers that show files. The phone may ask for those
        from now on. Each gets its `media` before the files have been inspected."""
        found = []
        for row in rows:
            if row["id"] in self._seen:
                continue
            if row["kind"] == "prompt" and "/pcode/pastes/" in row["text"]:
                from pcode.prompt_images import pasted_images

                names = pasted_images(row["text"])
            elif row["kind"] == "answer" and row.get("state") == "done":
                names = shown_files(row["text"])
            else:
                continue
            self._seen.add(row["id"])
            if names:
                self._names.update(names)
                row["media"] = [{"path": name, "pending": True} for name in names]
                found.append((row, names))
        return found

    def reset_rows(self) -> None:
        """Allow main transcript rows to be scanned again without dropping side-thread files."""
        self._seen = {key for key in self._seen if key.startswith("aside:")}

    def aside_media_paths(self, aside: dict) -> list[str]:
        """Register files shown in `aside` (pasted question images, settled answer media)
        and return their ordered unique paths."""
        names: list[str] = []
        question = str(aside.get("question", ""))
        if "/pcode/pastes/" in question:
            from pcode.prompt_images import pasted_images

            names.extend(pasted_images(question))
        if aside.get("status") != "running":
            names.extend(shown_files(str(aside.get("answer", ""))))
        unique = list(dict.fromkeys(names))
        if unique:
            self._names.update(unique)
        return unique

    def answer(self, message: dict) -> dict:
        """The piece of a file the phone's `message` asks for, or why it can't have it."""
        name, stamp = str(message.get("path", "")), str(message.get("stamp", ""))
        offset = message.get("offset", 0)
        if not self._shows(message, name):
            return {"error": "No answer in this session shows this file."}
        try:
            with _opened(name) as (file, _, info):
                size = info.st_size
                if stamp_of(info) == stamp:
                    if type(offset) is not int or not 0 <= offset < size:
                        return {"error": "This part of the file doesn't exist."}
                    data = os.pread(file, PIECE_BYTES, offset)
                    # Written to as it was read, it could be half of each.
                    if stamp_of(os.fstat(file)) == stamp:
                        return {"error": "", "data": base64.b64encode(data).decode(), "bytes": size}
        except FileRefused as refused:
            return {"error": str(refused)}
        except OSError:
            logger.exception("Could not read a file an answer shows")
            return {"error": "Your Mac could not read this file."}
        return {"error": "This file has changed on your Mac.", "media": describe(name)}

    def poster(self, message: dict) -> dict:
        """A picture of the clip the phone's `message` names, to show before it has it."""
        name = str(message.get("path", ""))
        if not self._shows(message, name):
            return {"error": "No answer in this session shows this file."}
        try:
            with _opened(name) as (_, real, info):
                if real.suffix.lower() not in CLIPS:
                    return {"error": "Only a video has a preview."}
                if stamp_of(info) != str(message.get("stamp", "")):
                    return {"error": "This file has changed on your Mac."}
                data = _poster(real)
        except FileRefused as refused:
            return {"error": str(refused)}
        except OSError, subprocess.SubprocessError:
            logger.warning("Could not make a video's preview")
            return {"error": "Your Mac could not make a preview."}
        return {"error": "", "data": base64.b64encode(data).decode(), "bytes": len(data)}

    def _shows(self, message: dict, name: str) -> bool:
        return message.get("session") == self.session and name in self._names


# What their headers say of them


def page_title(head: bytes) -> str:
    # Not one pattern, which takes minutes over a page with thousands of unfinished ones.
    lower = head.lower()
    start = lower.find(b">", lower.find(b"<title")) if b"<title" in lower else -1
    end = lower.find(b"</title", start)
    if start < 0 or end < 0:
        return ""
    return " ".join(html.unescape(head[start + 1 : end].decode(errors="replace")).split())[:120]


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
    return size if size and all(0 < side <= _MAX_SIDE for side in size) else None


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
    start = head.find(b"<svg")
    tag = head[start : start + 4096].partition(b">")[0].decode(errors="replace")
    sides = [
        re.search(rf"""\s{side}\s*=\s*["']\s*([\d.]+)(?:px)?\s*["']""", tag)
        for side in ("width", "height")
    ]
    box = re.search(
        r"""\sviewBox\s*=\s*["']\s*[-\d.]+[\s,]+[-\d.]+[\s,]+([\d.]+)[\s,]+([\d.]+)\s*["']""",
        tag,
    )
    if all(sides):
        shape = [side[1] for side in sides]
    elif box:
        shape = [box[1], box[2]]
    else:
        return None
    try:
        width, height = (round(float(side)) for side in shape)
    except ValueError, OverflowError:
        return None
    return width, height
