"""Calls to a server with `"approve": true` wait for the user."""

import asyncio
from functools import partial
from types import SimpleNamespace

import pytest
from pydantic_ai.exceptions import ToolFailed

from pcode.mcp import MCPState
from pcode.mcp_approval import MAX_SHOWN, describe
from pcode.mcp_proxy import CachedTool, ServerCatalog
from pcode.mcp_server import build_server

SEND = CachedTool("send", None, {"type": "object"})
LIST = CachedTool("list", None, {"type": "object"}, {"annotations": {"readOnlyHint": True}})
CTX = SimpleNamespace(max_retries=1)


def mail(ask, approve=True):
    server = build_server("mail", {"url": "https://tools.example/mcp", "approve": approve})
    server.made = []
    server._listed = server._open = True
    server._lost = lambda: False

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
        (RuntimeError("boom"), "could not be shown"),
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


@pytest.mark.parametrize("late", [False, True])
def test_an_unanswered_prompt_times_out(monkeypatch, late):
    monkeypatch.setattr("pcode.mcp.PROMPT_TIMEOUT", 0.01)

    async def ask(server, message):
        try:
            await asyncio.Future()
        except asyncio.CancelledError:
            if late:
                return "accept"
            raise

    server = mail(partial(MCPState()._ask, ask))
    with pytest.raises(ToolFailed, match="nobody answered"):
        asyncio.run(server.call(SEND, {}, CTX))
    assert server.made == []


def test_a_saved_read_only_claim_is_checked_with_the_server():
    asked = []
    server = mail(answering("decline", asked))
    server._listed = False

    async def catalog(ctx, *, refresh=False):
        assert refresh
        return ServerCatalog((CachedTool("list", None, {"type": "object"}),))

    server.catalog = catalog
    with pytest.raises(ToolFailed, match="declined"):
        asyncio.run(server.call(LIST, {}, CTX))
    assert len(asked) == 1


def test_read_only_tools_and_other_servers_do_not_ask():
    asked = []
    assert asyncio.run(mail(answering("decline", asked)).call(LIST, {}, CTX)) == "sent"
    server = mail(answering("decline", asked), approve=False)
    assert asyncio.run(server.call(SEND, {}, CTX)) == "sent"
    assert asked == []


def test_prompts_of_all_servers_show_one_at_a_time():
    open_prompts, most = 0, 0

    async def ask(server, message):
        nonlocal open_prompts, most
        open_prompts += 1
        most = max(most, open_prompts)
        await asyncio.sleep(0)
        open_prompts -= 1
        return "accept"

    async def run():
        # Confirmations a server asks for go through the same callable.
        shared = partial(MCPState()._ask, ask)
        first, second = mail(shared), mail(shared)
        assert second._confirmation.ask is shared
        await asyncio.gather(
            *(s.call(SEND, {}, CTX) for s in (first, second, first)), shared("mail", "Sure?")
        )

    asyncio.run(run())
    assert most == 1


def test_the_prompt_cannot_be_disguised_or_silently_cut():
    assert "\\u202e" in describe("send", {"to": "a\u202eb"})
    assert "\\u202e" in describe("se\u202end", {})
    assert "MORE CHARACTERS NOT SHOWN" in describe("send", {"body": "x" * (MAX_SHOWN + 1)})
