"""Telling an image from other files, and sending a request only the images it should carry.

The bytes decide what a file is, never its name, so a misnamed file is not sent
under the wrong media type.

What a request carries is judged per request, by `ImageGate`, not by the tool or
prompt that brought an image in. History keeps every picture: a `/model` switch
to a text-only model must not make the next request fail, and the switch back
must find the image still there. A request gets only the images its model can
see, and only the newest few, since each one is sent again with every request
after it. The catalog (`model_metadata`) says what a model takes;
`PCODE_IMAGE_INPUT=on|off` overrides it.

A model the catalog says nothing about gets the images: a wrong guess costs one
rejected request, while withholding them would hide a picture it could read.
When a provider rejects a request over its images, the same request goes again
without them and later ones leave them out too, so a rejection never sticks.
"""

import hashlib
import os
from contextlib import AsyncExitStack, asynccontextmanager
from dataclasses import dataclass, replace

from pydantic_ai.capabilities import AbstractCapability
from pydantic_ai.exceptions import (
    FallbackExceptionGroup,
    ModelContextWindowExceededError,
    ModelHTTPError,
)
from pydantic_ai.messages import (
    BinaryContent,
    CapabilityEvent,
    ImageUrl,
    ModelRequest,
    ModelResponse,
    ToolReturn,
    ToolReturnPart,
    UploadedFile,
    UserPromptPart,
    is_multi_modal_content,
)
from pydantic_ai.models import Model
from pydantic_ai.models.wrapper import WrapperModel

from pcode import model_metadata
from pcode.diagnostics import error_details
from pcode.model_metadata import refresh_context
from pcode.models import runs_own_loop
from pcode.tool_display import command_text

# Anthropic refuses an image whose base64 is over 5 MiB, the strictest limit of
# the mainstream providers; base64 is 4/3 the size. A refused image fails every
# request after it, since history keeps it, so a larger one is described
# instead. (Harness's own cap, 5,000,000 raw bytes, lets a 4 MB PNG through.)
MAX_IMAGE_BYTES = 5 * 1024 * 1024 * 3 // 4
# Anthropic also refuses an image over 8000 pixels on a side.
MAX_IMAGE_SIDE = 8000

# What one request may carry, newest first. Gemini takes 20 MB of inline data
# per request, base64 included; Anthropic 32 MB and 100 images. Past this the
# provider refuses the request, and so would the summary request that `/compact`
# sends to shrink it.
MAX_REQUEST_IMAGES = 20
MAX_REQUEST_IMAGE_BYTES = 12_000_000
# Older images are left out this many at a time, so which ones a request carries
# changes once every so many new images rather than with each: every change ends
# the provider's prompt cache at the first image it touches.
IMAGE_STEP = 10

# Names worth a second look when Harness took the bytes for text: a GIF can have
# no null byte in its first 8 KB, which is all that check reads.
IMAGE_SUFFIXES = frozenset({".png", ".jpg", ".jpeg", ".gif", ".webp"})

# A data URL can be the whole image; a note only needs to say which one it was.
NOTE_URL_CHARS = 80

# Set on a message `degrade_images` copied, naming the one it was copied from.
# Not a field, so it is never serialized or sent.
ORIGINAL = "_pcode_before_image_gate"

NOT_ACCEPTED = "This model does not accept images."
REFUSED = "The provider refused a request carrying it, so it is left out for this model."
TOO_MANY = "Older images are left out to keep the request small; read the file again to see it."

# Images each model's provider refused, by `_model_key` and `_identity`. Kept for
# the process only: after a restart one more rejection finds them again.
_refused: dict[str, set[str]] = {}


def image_type(data: bytes) -> str | None:
    """The media type of a PNG, JPEG, GIF or WebP, read from its leading bytes."""
    if data.startswith(b"\x89PNG\r\n\x1a\n"):
        return "image/png"
    if data.startswith(b"\xff\xd8\xff"):
        return "image/jpeg"
    if data.startswith((b"GIF87a", b"GIF89a")):
        return "image/gif"
    if data.startswith(b"RIFF") and data[8:12] == b"WEBP":
        return "image/webp"
    return None


def image_pixels(data: bytes) -> tuple[int, int] | None:
    """Width and height of a PNG or GIF from its header; None for anything else."""
    if data.startswith(b"\x89PNG\r\n\x1a\n") and data[12:16] == b"IHDR" and len(data) >= 24:
        return int.from_bytes(data[16:20], "big"), int.from_bytes(data[20:24], "big")
    if data.startswith((b"GIF87a", b"GIF89a")) and len(data) >= 10:
        return int.from_bytes(data[6:8], "little"), int.from_bytes(data[8:10], "little")
    return None


def unsendable(raw: bytes) -> str | None:
    """Why no provider would take the image in `raw`, or None when one would."""
    if len(raw) > MAX_IMAGE_BYTES:
        return f"{len(raw)} bytes, and the limit is {MAX_IMAGE_BYTES}"
    pixels = image_pixels(raw)
    if pixels and max(pixels) > MAX_IMAGE_SIDE:
        return f"{pixels[0]}x{pixels[1]} pixels, and the limit is {MAX_IMAGE_SIDE} on a side"
    return None


def _serving(model: str | Model) -> str | Model:
    """The model behind any wrappers and failover chain: metadata is kept by instance."""
    from pcode.fallback_chains import FailoverModel

    while isinstance(model, (WrapperModel, FailoverModel)):
        model = model.wrapped if isinstance(model, WrapperModel) else model.active_model
    return model


def image_support(model: str | Model) -> bool | None:
    """Whether the model takes images, or None when nothing says."""
    setting = os.environ.get("PCODE_IMAGE_INPUT", "").strip().lower()
    if setting in ("on", "off"):
        return setting == "on"
    model = _serving(model)
    kinds = model_metadata.model_inputs(model)
    if kinds:
        return "image" in kinds
    if isinstance(model, str):
        from pcode.accounts import strip_profile

        provider, _, name = strip_profile(model).partition(":")
    else:
        provider, name = model.system, model.model_name
    # Codex's account catalog may not list Astra's input modalities yet.
    if provider == "openai-codex" and name == "gpt-6.3-astra":
        return True
    # Claude Code serves only Claude models, which all take images, so an alias
    # the catalog has no row for (`claude:opus`) still counts. Antigravity
    # serves Gemini and Claude models, all of which do too; no catalog lists
    # Antigravity, and its adapter sends image blocks.
    if provider == "claude":
        return True
    if provider == "antigravity" and name.startswith(("gemini", "claude")):
        return True
    # Grok Build takes images whatever model answers, a text-only one included
    # (each one offered was tried, 2026-12-23).
    if provider == "grok":
        return True
    return None


def is_image(item: object) -> bool:
    if isinstance(item, BinaryContent):
        return item.is_image
    if isinstance(item, UploadedFile):
        return item.media_type.startswith("image/")
    return isinstance(item, ImageUrl)


def has_files(value: object) -> bool:
    """Whether a tool's result holds a file (an image, a PDF) rather than only text.

    A file cannot be truncated or spilled the way text can: serialized, it is a
    wall of base64 that no model reads as the file.
    """
    if isinstance(value, ToolReturn):
        value = value.return_value
    if is_multi_modal_content(value):
        return True
    return isinstance(value, (list, tuple)) and any(is_multi_modal_content(i) for i in value)


def _images_in(part) -> list:
    """The images a request part carries at its top level, where providers look for them."""
    if isinstance(part, UserPromptPart):
        content = [] if isinstance(part.content, str) else part.content
    elif isinstance(part, ToolReturnPart):
        content = part.content if isinstance(part.content, (list, tuple)) else [part.content]
    else:
        return []
    return [item for item in content if is_image(item)]


def _note(item, why: str) -> str:
    match item:
        case BinaryContent():
            what = f"{item.media_type}, {len(item.data)} bytes"
        case UploadedFile():
            what = f"{item.media_type}, uploaded file"
        case _:
            what = item.url[:NOTE_URL_CHARS] + ("…" if len(item.url) > NOTE_URL_CHARS else "")
    return f"[Image omitted ({what}). {why}]"


def _without(part, notes: dict[int, str]):
    """`part` with each image named in `notes` (by `id`) swapped for its note."""
    if not any(id(item) in notes for item in _images_in(part)):
        return part
    content = part.content
    if not isinstance(content, (list, tuple)):
        # A tool that returned the picture and nothing else.
        return replace(part, content=notes[id(content)])
    items = [notes.get(id(item), item) for item in content]
    if isinstance(part, ToolReturnPart) and all(isinstance(item, str) for item in items):
        # Nothing but text left: one string reads better than a JSON list of lines.
        items = "\n".join(items)
    return replace(part, content=items)


def _requests(messages):
    return [m for m in messages if isinstance(m, ModelRequest)]


def _first_kept(sizes: list[int]) -> int:
    """Index of the oldest image a request keeps; the ones before it are left out.

    The line moves `IMAGE_STEP` images at a time. Only when the newest step
    alone is over the byte budget does it fall back to the newest that fit.
    """
    count = len(sizes)
    for first in range(0, count, IMAGE_STEP):
        if count - first <= MAX_REQUEST_IMAGES and sum(sizes[first:]) <= MAX_REQUEST_IMAGE_BYTES:
            return first
    first, spent = count, 0
    while (
        first
        and count - first < MAX_REQUEST_IMAGES
        and spent + sizes[first - 1] <= MAX_REQUEST_IMAGE_BYTES
    ):
        first -= 1
        spent += sizes[first]
    return first


def _all_images(messages: list) -> list:
    return [i for m in _requests(messages) for part in m.parts for i in _images_in(part)]


def _identity(item) -> str:
    """What names an image across requests: its bytes, or where they live."""
    match item:
        case BinaryContent():
            return hashlib.sha256(item.data).hexdigest()
        case UploadedFile():
            return item.file_id
        case _:
            return item.url


def _model_key(model: str | Model) -> str:
    model = _serving(model)
    return model if isinstance(model, str) else model.model_id


def degrade_images(messages: list, model: str | Model) -> list:
    """`messages` as a request to `model` should carry them.

    Images the model cannot see or its provider refused become notes, and so do
    the oldest when the rest would be over `MAX_REQUEST_IMAGES` or
    `MAX_REQUEST_IMAGE_BYTES`.
    """
    images = _all_images(messages)
    if image_support(model) is False:
        return _with_notes(messages, {id(item): _note(item, NOT_ACCEPTED) for item in images})
    notes = {}
    if refused := _refused.get(_model_key(model)):
        notes = {id(i): _note(i, REFUSED) for i in images if _identity(i) in refused}
        images = [item for item in images if id(item) not in notes]
    first = _first_kept([len(i.data) if isinstance(i, BinaryContent) else 0 for i in images])
    notes |= {id(item): _note(item, TOO_MANY) for item in images[:first]}
    return _with_notes(messages, notes)


def _with_notes(messages: list, notes: dict[int, str]) -> list:
    """`messages` with each image named in `notes` (by `id`) swapped for its note.

    The same list comes back when nothing changes. Otherwise the changed messages
    are copies, each holding the message it was made from (see `as_in_history`).
    """
    if not notes:
        return messages
    result = []
    for message in messages:
        if isinstance(message, ModelRequest):
            parts = [_without(part, notes) for part in message.parts]
            if any(new is not old for new, old in zip(parts, message.parts, strict=True)):
                original, message = message, replace(message, parts=parts)
                object.__setattr__(message, ORIGINAL, original)
        result.append(message)
    return result


def as_in_history(messages: list) -> list:
    """`messages` with every copy `degrade_images` made swapped back for its original.

    `RequestCheckpoint` sees a request after this gate; what it saves for a
    failed turn to recover must still hold the pictures the gate left out.
    """
    return [getattr(message, ORIGINAL, message) for message in messages]


@dataclass(kw_only=True)
class ImagesRefusedEvent(CapabilityEvent, namespace="pcode_images", name="refused"):
    """A provider rejected a request over its images, and took it without them."""

    text: str


# How servers whose adapter has no `ModelContextWindowExceededError` word an overflow.
OVERFLOWS = ("too long", "context length", "context window", "context size", "maximum context")


def _over_images(error: Exception, model: Model) -> bool:
    """Whether leaving the images out may get the request in `error` accepted.

    A model known to take images must say the image is the problem. Any other one
    may word it without the word ("content must be a string"), so there every
    malformed-request answer counts; if images were not it, the resend fails too.
    """
    if not isinstance(error, ModelHTTPError) or isinstance(error, ModelContextWindowExceededError):
        return False
    status, body = error.status_code, str(error.body).lower()
    if status in (401, 402, 403, 408, 429):
        return False
    if status == 413:  # The request is too big, and images are most of it.
        return True
    named = "image" in body
    if "image" in model_metadata.model_inputs(_serving(model)):
        return named and status < 500
    if named:
        return status <= 500
    return status in (400, 415, 422) and not any(words in body for words in OVERFLOWS)


def _suspects(messages: list) -> list:
    """The images to leave out after a rejection: the ones no answer followed yet.

    Earlier ones were accepted before, so they go only if that was not enough.
    """
    last = max((n for n, m in enumerate(messages) if isinstance(m, ModelResponse)), default=-1)
    return _all_images(messages[last + 1 :]) or _all_images(messages)


class _ResendWithoutImages(WrapperModel):
    """Send a request its provider rejects over an image again without it.

    Here rather than in the turn's retry loop so workers and side questions
    recover too. A rejection comes before any output: adapters read the first
    event before handing over a stream.
    """

    def __init__(self, wrapped: Model, gate: "ImageGate") -> None:
        super().__init__(wrapped)
        self._gate = gate

    async def _send(self, messages, send, run_context=None):
        left_out: list = []
        reason = None
        while True:
            try:
                answer = await send(messages)
                break
            except (ModelHTTPError, FallbackExceptionGroup) as error:
                # A chain tries every model before it gives up, then raises them all.
                errors = getattr(error, "exceptions", [error])
                rejection = next((e for e in errors if _over_images(e, self.wrapped)), None)
                suspects = _suspects(messages)
                if not suspects or rejection is None:
                    raise
                reason = reason or rejection
                left_out += suspects
                messages = _with_notes(messages, {id(i): _note(i, REFUSED) for i in suspects})
        if reason is not None:
            # Only now is it known that the images were the problem.
            for key in self._keys():
                _refused.setdefault(key, set()).update(map(_identity, left_out))
            if run_context is not None:
                await self._report(run_context, len(left_out), reason)
        return answer

    def _keys(self) -> set[str]:
        """The models that refused: every one of a failover chain, else the one wrapped."""
        model = self.wrapped
        while isinstance(model, WrapperModel):
            model = model.wrapped
        return {_model_key(candidate) for candidate in getattr(model, "models", [model])}

    async def _report(self, run_context, count: int, error: ModelHTTPError) -> None:
        what, them = ("an image", "it") if count == 1 else (f"{count} images", "them")
        why = str(error_details(error).get("provider_message") or "").rstrip(".")
        # Events belong to a capability, so the gate signs this one.
        await run_context.attributed_to(self._gate).emit(
            ImagesRefusedEvent(
                text=command_text(
                    f"{_model_key(self.wrapped)} refused {what}, so the request was sent again "
                    f"without {them}{f' ({why})' if why else ''}. "
                    f"The conversation keeps {them} for another model."
                )
            )
        )

    async def request(self, messages, model_settings, model_request_parameters):
        return await self._send(
            messages,
            lambda sent: self.wrapped.request(sent, model_settings, model_request_parameters),
        )

    @asynccontextmanager
    async def request_stream(
        self, messages, model_settings, model_request_parameters, run_context=None
    ):
        async with AsyncExitStack() as stack:
            yield await self._send(
                messages,
                lambda sent: stack.enter_async_context(
                    self.wrapped.request_stream(
                        sent, model_settings, model_request_parameters, run_context
                    )
                ),
                run_context,
            )


class ImageGate(AbstractCapability):
    """Send each request only the images it should carry; history keeps them all."""

    def get_wrapper_model(self, model: Model) -> Model | None:
        # An agent running its own loop keeps the conversation, and replays it as text.
        return None if runs_own_loop(model) else _ResendWithoutImages(model, self)

    async def before_model_request(self, ctx, request_context):
        if not _all_images(request_context.messages):
            return request_context
        # The account's own answer may not be in memory yet for a model other
        # than the conversation's (a sub-agent's).
        await refresh_context(request_context.model)
        messages = degrade_images(request_context.messages, request_context.model)
        if messages is request_context.messages:
            return request_context
        return replace(request_context, messages=messages)
