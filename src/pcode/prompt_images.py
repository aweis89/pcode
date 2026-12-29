"""A prompt that names an image file sends the picture with it.

The prompt stays text. A path in it is whatever put it there: `@` completion,
a file dropped on the terminal (which types its path, shell-escaped or quoted),
`/paste-image` (which saves the clipboard's image to a file first), or the
user. When the turn starts, each path that names a PNG, JPEG, GIF or WebP file
is read and sent after the text, labelled with the path as typed so the model
can tell several apart. Queues, `/continue`, history recall
and the session host all carry the text alone, and attach again from it.

Whether the model can see the picture is `ImageGate`'s call, per request, as
for any other image; the conversation keeps it either way.
"""

import hashlib
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
from dataclasses import dataclass, field
from pathlib import Path
from urllib.parse import unquote, urlsplit

from pydantic_ai.messages import BinaryImage

from pcode.images import IMAGE_SUFFIXES, MAX_IMAGE_BYTES, image_support, image_type, unsendable

# A prompt naming more than this is more likely a list of files to work on
# than pictures to look at; the request budget would drop the rest anyway.
MAX_PROMPT_IMAGES = 10
# How long a pasted image is kept for a prompt (or a resend) to name it.
PASTE_DAYS = 30
# The longest side a pasted image too large to send is shrunk to. Anthropic
# scales anything over 1568 down itself, so more would only cost bytes.
PASTE_SIDE = 2000

# A quoted path, quotes at its edges only (so the apostrophe in "don't" opens
# nothing), or a run of non-space characters in which a backslash escapes the
# next one: the two ways terminals type a dropped file's path.
_TOKEN = re.compile(
    r"""(?<!\S)"([^"\n]+)"(?=[\s.,;:!?)\]]|$)"""
    r"""|(?<!\S)'([^'\n]+)'(?=[\s.,;:!?)\]]|$)"""
    r"""|((?:\\.|\S)+)"""
)
# Prose and Markdown around a path: "(see ./a.png)." or "`./a.png`" or "**a.png**".
_WRAPPING = "`<([{*_\"'"
_TRAILING = "`>)]}.,;:!?*_\"'"
# A fenced block is pasted output or code, whose file names are not requests.
_FENCE = re.compile(r"^(```|~~~).*?^\1", re.MULTILINE | re.DOTALL)
# So is a quoted line, such as Pcode.app's "Add to Message" adds.
_QUOTE = re.compile(r"^ {0,3}>.*$", re.MULTILINE)
# Dragging macOS's floating screenshot thumbnail types a path in its own
# temporary folder, which macOS deletes seconds to minutes later and guards
# with an ACL that only the app it was dropped on passes. Pcode.app copies it
# into the pastes folder at drop time; a terminal can't, so say what happened.
_SCREENSHOT_TEMP = "/TemporaryItems/NSIRD_"
SCREENSHOT_HINT = (
    "macOS only keeps a dragged screenshot thumbnail briefly; "
    "drag the saved file or paste the image with Ctrl+V instead"
)


@dataclass
class Attached:
    """What the model is sent for a prompt, and what to tell the user about it."""

    content: str | list
    names: list[str] = field(default_factory=list)
    problems: list[str] = field(default_factory=list)

    def report(self, model) -> tuple[str, list[str]]:
        """What to tell the user: a note of what came along, and warnings."""
        from pcode.fallback_chains import unwrap_failover

        note, warnings = "", []
        if self.names:
            model = unwrap_failover(model)
            name = model if isinstance(model, str) else model.model_id
            support = image_support(model)
            count = len(self.names)
            note = f"Attached {count} image{'s' * (count != 1)}: {', '.join(self.names)}"
            if support is None:
                note += f" (image support unknown for {name})"
            elif not support:
                warnings.append(
                    f"{name} does not accept images, so it gets a note in their place. "
                    "The conversation keeps them for a model that can."
                )
        return note, warnings + [f"Image not attached: {problem}." for problem in self.problems]


def _candidates(text: str):
    """Each path-like token in `text`, unescaped and unwrapped, that ends like an image."""
    for match in _TOKEN.finditer(_QUOTE.sub("", _FENCE.sub("", text))):
        quoted = match.group(1) or match.group(2)
        token = quoted if quoted is not None else re.sub(r"\\(.)", r"\1", match.group(3))
        token = token.lstrip(_WRAPPING).rstrip(_TRAILING)
        # A Markdown link or image, `[shot](./shot.png)`: the target.
        token = token.rpartition("](")[2]
        if token.startswith("file://"):
            try:
                token = unquote(urlsplit(token).path)
            except ValueError:
                continue
        token = token.removeprefix("@")
        if Path(token).suffix.lower() in IMAGE_SUFFIXES:
            yield token


def pastes_path() -> Path:
    """Where pasted images are kept: under pcode's state, never the workspace."""
    state = Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local" / "state")
    return state / "pcode" / "pastes"


def is_paste(path: Path) -> bool:
    """Whether this is a name Pcode gives a pasted picture in its own storage."""
    return path.parent == pastes_path() and bool(
        re.fullmatch(r"paste-[0-9a-f]{12}\.png", path.name)
    )


def pasted_images(text: str) -> list[str]:
    """Pcode's own pasted pictures named in a prompt, in order, for the phone to show."""
    if "/pcode/pastes/" not in text:
        return []
    found: list[str] = []
    for token in _candidates(text):
        if (
            token.startswith(("~/", "/"))
            and token not in found
            and is_paste(Path(token).expanduser())
        ):
            found.append(token)
            if len(found) == MAX_PROMPT_IMAGES:
                break
    return found


def save_paste(data: bytes) -> Path:
    """Write a pasted PNG where a prompt can name it; the same image keeps one file.

    Pastes older than `PASTE_DAYS` are removed on the way: a session that still
    names one gets a note that the file is gone, which is all a prompt holds.
    """
    return save_image(pastes_path(), f"paste-{hashlib.sha256(data).hexdigest()[:12]}.png", data)


def save_image(folder: Path, name: str, data: bytes) -> Path:
    """Write `data` as `folder/name`, removing what `PASTE_DAYS` has passed for there."""
    folder.mkdir(parents=True, exist_ok=True, mode=0o700)
    cutoff = time.time() - PASTE_DAYS * 24 * 60 * 60
    for old in folder.glob(f"{name.partition('-')[0]}-*"):
        try:
            if old.stat().st_mtime < cutoff:
                old.unlink()
        except OSError:
            pass
    path = folder / name
    # Whole or not at all: the app may be reading the same picture for a thumbnail.
    # A screenshot can hold anything that was on screen: readable by you only.
    descriptor, made = tempfile.mkstemp(prefix=f"{name.partition('-')[0]}-", dir=folder)
    try:
        with os.fdopen(descriptor, "wb") as file:
            file.write(data)
        os.replace(made, path)
    except OSError:
        Path(made).unlink(missing_ok=True)
        raise
    return path


def paste(data: bytes) -> tuple[Path, str]:
    """Save a pasted image for a prompt to name, and say why it can't be sent, if so.

    A full-screen Retina screenshot is often over the size providers take; on
    macOS it is shrunk with `sips` (built in) so the paste still works.
    """
    path = save_paste(data)
    why = unsendable(data)
    if why and sys.platform == "darwin" and shutil.which("sips"):
        try:
            subprocess.run(
                ("sips", "--resampleHeightWidthMax", str(PASTE_SIDE), str(path)),
                capture_output=True,
                timeout=30,
                check=True,
            )
            why = unsendable(path.read_bytes())
        except OSError, subprocess.SubprocessError:
            pass
    return path, why or ""


def reference(path: Path) -> str:
    """`path` as a prompt names it, quoted when it holds a space."""
    text = str(path)
    home = str(Path.home())
    if text.startswith(home + os.sep):
        text = "~" + text[len(home) :]
    return f'"{text}"' if any(char.isspace() for char in text) else text


def attach(text: str, base: Path) -> Attached:
    """`text` with the images it names, read from disk; relative paths start at `base`."""
    attached = Attached(content=text)
    parts: list = [text]
    seen: set[Path] = set()
    for token in _candidates(text):
        path = Path(token).expanduser()
        path = path if path.is_absolute() else base / path
        temporary = _SCREENSHOT_TEMP in str(path)
        try:
            if not path.is_file():
                if temporary and path not in seen:
                    seen.add(path)
                    attached.problems.append(f"{token} is gone: {SCREENSHOT_HINT}")
                continue
            resolved = path.resolve()
            if resolved in seen:
                continue
            seen.add(resolved)
            if len(attached.names) == MAX_PROMPT_IMAGES:
                attached.problems.append(f"Only the first {MAX_PROMPT_IMAGES} images were attached")
                break
            size = path.stat().st_size
            if size > MAX_IMAGE_BYTES:
                # Not read: it could be anything, on any disk, and it can't be sent.
                limit = f"{size} bytes, and the limit is {MAX_IMAGE_BYTES}"
                attached.problems.append(f"{token} is too large to send: {limit}")
                continue
            raw = path.read_bytes()
        except OSError as error:
            why = error.strerror or error
            hint = f" ({SCREENSHOT_HINT})" if temporary else ""
            attached.problems.append(f"{token} could not be read: {why}{hint}")
            continue
        media_type = image_type(raw)
        if media_type is None:
            attached.problems.append(f"{token} is not a PNG, JPEG, GIF or WebP image")
        elif why := unsendable(raw):
            attached.problems.append(f"{token} is too large to send: {why}")
        else:
            parts += [
                f"[{token} | {media_type} | {len(raw)} bytes]",
                BinaryImage(raw, media_type=media_type),
            ]
            attached.names.append(token)
    if attached.names:
        attached.content = parts
    return attached
