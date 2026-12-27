"""Files a phone attaches to a message, for `pcode mobile`.

They are kept where pasted images are, and the message names them by path, as one
written in Pcode.app does. So an image goes to the model with the message
(`pcode.prompt_images`), and any other file is there for it to read.
"""

from __future__ import annotations

import base64
import hashlib
import re

from pcode.images import image_type
from pcode.prompt_images import paste, pastes_path, reference, save_image

# The largest file taken, and so the most a connection holds while one comes in.
MAX_UPLOAD_BYTES = 25_000_000
# The end of a long name is what says what kind of file it is.
MAX_NAME = 80


class UploadError(Exception):
    """Why a file was not taken, for the phone to show."""


def save(name: str, data: bytes) -> str:
    """Keep `data`, and return how a message names it."""
    if not data:
        raise UploadError(f"{name} is empty.")
    if image_type(data):
        path, why = paste(data)
        if why:
            raise UploadError(f"{name} is too large to send: {why}.")
        return reference(path)
    safe = re.sub(r"[^\w.-]+", "-", name)[-MAX_NAME:].lstrip(".-") or "file"
    digest = hashlib.sha256(data).hexdigest()[:12]
    # In full: only images are looked up under `~`.
    path = str(save_image(pastes_path(), f"file-{digest}-{safe}", data))
    return f'"{path}"' if any(char.isspace() for char in path) else path


class Upload:
    """The file one phone is sending, piece by piece: a single frame would hold up the pings
    that tell the phone its computer is there."""

    def __init__(self) -> None:
        self._id = ""
        self._data = bytearray()

    def add(self, identity: str, piece: str) -> None:
        """Take the next piece, or the first of another file, which drops one left unfinished."""
        if identity != self._id:
            self._id, self._data = identity, bytearray()
        try:
            self._data += base64.b64decode(piece, validate=True)
        except ValueError:
            raise UploadError("The file did not arrive whole. Try again.") from None
        if len(self._data) > MAX_UPLOAD_BYTES:
            self.take()
            raise UploadError(f"The limit is {MAX_UPLOAD_BYTES // 1_000_000} MB per file.")

    def take(self) -> bytes:
        """What has arrived, which is then forgotten."""
        data = bytes(self._data)
        self._id, self._data = "", bytearray()
        return data
