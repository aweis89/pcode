"""`message_user` reaches the user as streamed assistant text, live and in the journal."""

import asyncio
import json

import pytest
from pydantic_ai import Agent
from pydantic_ai.messages import (
    FunctionToolCallEvent,
    ModelRequest,
    ModelResponse,
    PartEndEvent,
    PartStartEvent,
    ToolCallPart,
    ToolReturnPart,
)
from pydantic_ai.models.function import DeltaToolCall, FunctionModel

from pcode.agent import create_coder
from pcode.antigravity import replay_text
from pcode.aside_guard import REFUSED_TOOLS
from pcode.live import AgentRuntime
from pcode.runtime import Message, TextDelta, ToolStarted, ToolSummary
from pcode.sessions import SavedSession
from pcode.user_messages import MESSAGE_USER, PHASE, UserMessageStream, message_text

TEXT = 'It retries "3" times:\n\n```py\nsleep(2**n)  # é 🙂\n```'


def pieces(text, size):
    return [text[i : i + size] for i in range(0, len(text), size)]


def runtime_for(model, tmp_path, session=None):
    agent = Agent(FunctionModel(stream_function=model), capabilities=[create_coder(tmp_path)])
    return AgentRuntime(agent, session)


async def collect(runtime, prompt="Go"):
    return [event async for event in runtime.stream(prompt)]


async def tells_then_works(messages, info):
    """One response that starts a command, tells the user, then a final answer."""
    if len(messages) == 1:
        yield {0: DeltaToolCall(name="shell", json_args='{"command": "true"}', tool_call_id="s")}
        yield {1: DeltaToolCall(name=MESSAGE_USER, json_args="", tool_call_id="m")}
        # ASCII escapes, so pieces split `\\n`, `\\"` and surrogate pairs.
        for piece in pieces(json.dumps({"message": TEXT}), 3):
            yield {1: DeltaToolCall(json_args=piece)}
        return
    yield "All done."


def test_it_streams_as_text_ahead_of_the_calls_beside_it(tmp_path):
    events = asyncio.run(collect(runtime_for(tells_then_works, tmp_path)))

    told = [e for e in events if isinstance(e, TextDelta) and e.phase == PHASE]
    assert len(told) > 5 and "".join(e.text for e in told) == TEXT
    assert [e for e in events if isinstance(e, Message)] == [
        Message(TEXT, PHASE),
        Message("All done."),
    ]
    # No tool row of its own, and shown before the shell's: a tool row in between
    # would make Pcode.app read the text as a progress note.
    rows = [e for e in events if isinstance(e, (ToolStarted, ToolSummary))]
    assert {e.name for e in rows} == {"shell"}
    assert events.index(Message(TEXT, PHASE)) < events.index(rows[0])


def test_the_journal_keeps_it_for_a_resumed_transcript(tmp_path):
    session = SavedSession.create("test", tmp_path, root=tmp_path / "sessions")
    try:
        asyncio.run(collect(runtime_for(tells_then_works, tmp_path, session)))
        shown = [r for r in session.transcript_records() if r["kind"] == "Message"]
        assert [(r["markdown"], r["phase"]) for r in shown] == [(TEXT, PHASE), ("All done.", "")]
        # The answer is still the turn's last message.
        node = session.tree.nodes[session.tree.active]
        assert node.response == "All done." and node.earlier == [TEXT]
    finally:
        session.close()


@pytest.mark.parametrize(
    ("args", "text"),
    [
        (None, ""),
        ("", ""),
        ('{"mess', ""),
        ('{"message": "Hel', "Hel"),
        ('{"message": 3}', ""),
        ({"message": "Whole"}, "Whole"),
        ("not json", ""),
    ],
)
def test_message_text_reads_whatever_has_arrived(args, text):
    assert message_text(args, partial=True) == text


def part(args, name=MESSAGE_USER, call="m"):
    return ToolCallPart(name, args, call)


def shown(*events):
    stream = UserMessageStream()
    return [out for event in events for out in stream.update(event)]


def test_a_cut_off_call_is_not_recorded_as_a_message():
    cut = part('{"message": "The fix is')
    assert shown(
        PartStartEvent(index=0, part=cut),
        PartEndEvent(index=0, part=cut),
        FunctionToolCallEvent(cut),
        PartStartEvent(index=0, part=part({"message": "The fix is in."}, call="m2")),
        PartEndEvent(index=0, part=part({"message": "The fix is in."}, call="m2")),
    ) == [
        TextDelta("The fix is", PHASE),
        Message("The fix is"),
        TextDelta("The fix is in.", PHASE),
        Message("The fix is in.", PHASE),
    ]


def test_a_call_the_stream_did_not_show_whole_is_shown_when_it_runs():
    whole = part('{"message": "Hello there"}')
    # Its name came in two pieces.
    assert shown(
        PartStartEvent(index=0, part=part("", name="message_")),
        PartEndEvent(index=0, part=whole),
        FunctionToolCallEvent(whole),
    ) == [Message("Hello there", PHASE)]
    # Its part ended before its arguments did.
    late = shown(
        PartStartEvent(index=0, part=part('{"message": "Hel')),
        PartEndEvent(index=0, part=part('{"message": "Hel')),
        FunctionToolCallEvent(whole),
        FunctionToolCallEvent(whole),
    )
    assert late[-1] == Message("Hello there", PHASE)
    assert [out for out in late if isinstance(out, Message)] == [Message("Hel"), late[-1]]


def test_antigravity_is_told_it_was_said():
    """A model switch replays old tool calls clipped or dropped; an answer must survive whole."""
    long = "word " * 400
    history = [
        ModelResponse([ToolCallPart(MESSAGE_USER, {"message": long}, "m")]),
        ModelRequest([ToolReturnPart(MESSAGE_USER, "Shown to the user.", "m")]),
    ]
    text = replay_text(history)
    assert f"[Assistant]\n{long}" in text
    assert MESSAGE_USER not in text and "Shown to the user" not in text


def test_a_side_question_cannot_write_in_the_main_transcript():
    assert MESSAGE_USER in REFUSED_TOOLS
