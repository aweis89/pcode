"""`message_user`: text the model sends the user while it keeps working.

Newer Claude models return a note longer than a sentence or two that precedes a
tool call as a `thinking` block holding only a summary, so an answer written on
the way into more work never reached the user. Tool arguments come back whole
at any length. See `dev/mid-turn-text-visibility.md`.

Its text is shown as assistant text, not a tool row: `UserMessageStream` turns the
call into the `TextDelta` and `Message` events a text part gives, as it streams.
"""

from collections.abc import Iterator

from pydantic_ai.capabilities import Capability
from pydantic_ai.messages import (
    FunctionToolCallEvent,
    PartDeltaEvent,
    PartEndEvent,
    PartStartEvent,
    ToolCallPart,
    ToolCallPartDelta,
)
from pydantic_core import from_json

from pcode.runtime import Message, TextDelta

MESSAGE_USER = "message_user"
# `Message.phase` for this text, so a reader can tell it from a note on the way
# into a tool call, which Pcode.app folds.
PHASE = "to_user"


async def message_user(message: str) -> str:
    """Send a message directly to the user while continuing your work.

    Use it for answers to mid-turn questions and other findings or updates worth
    bringing to their attention. The message appears as assistant text. You can
    call this alongside other tools. End your turn with ordinary text.

    Args:
        message: The message, in Markdown.
    """
    # Already on screen: `UserMessageStream` showed it as the call streamed in.
    return "Shown to the user."


def user_message_tool() -> Capability:
    return Capability(tools=[message_user], id="message_user")


def message_text(args: str | dict | None, *, partial: bool = False) -> str:
    """The message in a call's arguments; with `partial`, as far as they have arrived."""
    if isinstance(args, str):
        try:
            args = from_json(args, allow_partial="trailing-strings" if partial else False)
        except ValueError:
            return ""
    text = args.get("message") if isinstance(args, dict) else None
    return text if isinstance(text, str) else ""


class UserMessageStream:
    """The runtime events for the `message_user` calls in one run's responses."""

    def __init__(self) -> None:
        # Calls still streaming, by response part index, and the text shown of each.
        self._parts: dict[int, ToolCallPart] = {}
        self._shown: dict[int, str] = {}
        # Calls whose whole message is out, by call id.
        self._sent: set[str] = set()

    def update(self, event) -> Iterator[TextDelta | Message]:
        if isinstance(event, PartStartEvent):
            # A retried request reuses the index of the part it abandoned.
            self._parts.pop(event.index, None)
            self._shown.pop(event.index, None)
            if isinstance(event.part, ToolCallPart) and event.part.tool_name == MESSAGE_USER:
                self._parts[event.index] = event.part
                yield from self._more(event.index)
        elif isinstance(event, PartDeltaEvent):
            if event.index in self._parts and isinstance(event.delta, ToolCallPartDelta):
                self._parts[event.index] = event.delta.apply(self._parts[event.index])
                yield from self._more(event.index)
        elif isinstance(event, PartEndEvent) and event.index in self._parts:
            del self._parts[event.index]
            shown = self._shown.pop(event.index, "")
            if isinstance(event.part, ToolCallPart) and (text := message_text(event.part.args)):
                self._sent.add(event.part.tool_call_id)
                yield Message(text, PHASE)
            elif shown:
                # Cut off, so the call will fail or its rest is still to come: end the
                # text on screen without recording it as something the user was told.
                yield Message(shown)
        elif isinstance(event, FunctionToolCallEvent) and event.part.tool_name == MESSAGE_USER:
            # Not seen whole while it streamed: a name sent in pieces, or arguments
            # that went on after the part had ended.
            if event.part.tool_call_id not in self._sent:
                if text := message_text(event.part.args):
                    self._sent.add(event.part.tool_call_id)
                    yield Message(text, PHASE)

    def _more(self, index: int) -> Iterator[TextDelta]:
        text = message_text(self._parts[index].args, partial=True)
        shown = self._shown.get(index, "")
        if len(text) > len(shown) and text.startswith(shown):
            self._shown[index] = text
            yield TextDelta(text[len(shown) :], PHASE)
