"""Keep the picture a tool showed the model, so the app can show it on the tool's row.

A screenshot reaches the model as bytes in the conversation and is never a file,
and a file it read may be a different picture by the time you look. Each one is
kept as the model saw it, for as long as a pasted image.
"""

from collections.abc import Sequence
from hashlib import sha256
from pathlib import Path

from pydantic_ai.messages import BinaryContent, FunctionToolResultEvent

from pcode.prompt_images import pastes_path, save_image

_SUFFIXES = {
    "image/png": "png",
    "image/jpeg": "jpg",
    "image/gif": "gif",
    "image/webp": "webp",
}


def seen_path() -> Path:
    """Beside the pastes: under pcode's state, never the workspace."""
    return pastes_path().with_name("seen")


def keep_image(image: BinaryContent) -> str:
    """The path `image` is kept at, or "" when it isn't a picture or can't be saved."""
    if not (suffix := _SUFFIXES.get(image.media_type)):
        return ""
    name = f"seen-{sha256(image.data).hexdigest()[:12]}.{suffix}"
    try:
        return str(save_image(seen_path(), name, image.data))
    except OSError:
        return ""


def saved_note(image: BinaryContent) -> str:
    """Where a screenshot tool's picture is, for a model to show it in its answer."""
    # The same file `keep` finds for the tool's row.
    return f" Saved to {path}" if (path := keep_image(image)) else ""


def keep(event: FunctionToolResultEvent) -> str:
    """The path of the first picture in a tool's result, or "" when it has none."""
    # `read_file` returns a picture in its result; a `ToolReturn`, beside it.
    for part in (event.part.content, event.content):
        if isinstance(part, BinaryContent):
            part = (part,)
        if not isinstance(part, Sequence) or isinstance(part, str):
            continue
        for item in part:
            if isinstance(item, BinaryContent) and item.media_type in _SUFFIXES:
                # Unsaved, only the row's thumbnail is lost.
                return keep_image(item)
    return ""
