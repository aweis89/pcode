"""Calls to a server with `"approve": true` wait for the user."""

import asyncio
from types import SimpleNamespace

import pytest
from pydantic_ai.exceptions import ToolFailed

from pcode import mcp_approval
from pcode.mcp_approval import MAX_SHOWN, describe
from pcode.mcp_proxy import CachedTool
from pcode.mcp_server import build_server

SEND = CachedTool("send", None, {"type": "object"})
LIST = CachedTool("list", None, {"type": "object"}, {"annotations": {"readOnlyHint": True}})
CTX = SimpleNamespace(max_retries=1)


def mail(ask, approve=True):
    server = build_server("mail", {"url": "https://tools.example/mcp", "approve": approve})
    server.made = []

    async def request(send):
        server.made.append(send)
        return "sent"

    server._request = request
    if ask is not None:
        server.confirm_with(ask)
    return server


def answering(answer, asked):
    async def ask(server, message):
        asked.append((server, message))
        if isinstance(answer, Exception):
            raise answer
        return answer

    return ask


def test_an_accepted_call_is_made_after_showing_what_it_is():
    asked = []
    server = mail(answering("accept", asked))
    assert asyncio.run(server.call(SEND, {"to": "ann"}, CTX)) == "sent"
    assert asked == [("mail", 'The agent wants to call "send" with:\n{\n  "to": "ann"\n}')]


@pytest.mark.parametrize(
    ("answer", "says"),
    [
        ("decline", "declined"),
        ("cancel", "dismissed"),
        ("unavailable", "nobody can be asked"),
        ("surprise", "nobody can be asked"),
        (ConnectionError(), "disconnected"),
    ],
)
def test_anything_but_accept_stops_the_call(answer, says):
    server = mail(answering(answer, []))
    with pytest.raises(ToolFailed, match=says):
        asyncio.run(server.call(SEND, {}, CTX))
    assert server.made == []


def test_without_a_user_to_ask_the_call_is_not_made():
    server = mail(None)
    with pytest.raises(ToolFailed, match="nobody can be asked"):
        asyncio.run(server.call(SEND, {}, CTX))
    assert server.made == []


def test_an_unanswered_prompt_times_out(monkeypatch):
    monkeypatch.setattr(mcp_approval, "PROMPT_TIMEOUT", 0.01)

    async def ask(server, message):
        await asyncio.Future()

    with pytest.raises(ToolFailed, match="nobody answered"):
        asyncio.run(mail(ask).call(SEND, {}, CTX))


def test_read_only_tools_and_other_servers_do_not_ask():
    asked = []
    assert asyncio.run(mail(answering("decline", asked)).call(LIST, {}, CTX)) == "sent"
    server = mail(answering("decline", asked), approve=False)
    assert asyncio.run(server.call(SEND, {}, CTX)) == "sent"
    assert asked == []


def test_parallel_calls_ask_one_at_a_time():
    open_prompts, most = 0, 0

    async def ask(server, message):
        nonlocal open_prompts, most
        open_prompts += 1
        most = max(most, open_prompts)
        await asyncio.sleep(0)
        open_prompts -= 1
        return "accept"

    async def run():
        first, second = mail(ask), mail(ask)
        second.approving = first.approving
        await asyncio.gather(*(s.call(SEND, {}, CTX) for s in (first, second, first)))

    asyncio.run(run())
    assert most == 1


def test_the_prompt_cannot_be_disguised_or_silently_cut():
    assert "\\u202e" in describe("send", {"to": "a\u202eb"})
    assert "\\u202e" in describe("se\u202end", {})
    assert "MORE CHARACTERS NOT SHOWN" in describe("send", {"body": "x" * (MAX_SHOWN + 1)})
