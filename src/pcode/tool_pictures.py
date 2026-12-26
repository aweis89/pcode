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


def keep(event: FunctionToolResultEvent) -> str:
    """The path of the first picture in a tool's result, or "" when it has none."""
    # `read_file` returns a picture in its result; a `ToolReturn`, beside it.
    for part in (event.part.content, event.content):
        if isinstance(part, BinaryContent):
            part = (part,)
        if not isinstance(part, Sequence) or isinstance(part, str):
            continue
        for item in part:
            if isinstance(item, BinaryContent) and (suffix := _SUFFIXES.get(item.media_type)):
                name = f"seen-{sha256(item.data).hexdigest()[:12]}.{suffix}"
                try:
                    return str(save_image(seen_path(), name, item.data))
                except OSError:
                    # Only the row's thumbnail is lost.
                    return ""
    return ""
