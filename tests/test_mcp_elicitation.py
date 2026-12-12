"""Confirmation boundaries, without a real account, terminal or server."""

import asyncio
from contextlib import asynccontextmanager, nullcontext
from types import SimpleNamespace
from unittest.mock import AsyncMock

import pytest
from mcp_types import ElicitRequestFormParams, ElicitRequestURLParams

from pcode.app import PreviewApp
from pcode.controller import VIEW_CALLS
from pcode.host import HostView
from pcode.mcp_elicitation import Confirmation
from pcode.pick_ui import Picked


def form(**schema):
    return ElicitRequestFormParams(message="Read A1?", requestedSchema={"type": "object", **schema})


def test_only_supported_forms_reach_the_user():
    async def run():
        ask = AsyncMock(return_value="accept")
        handler = Confirmation("sample", ask)
        url = ElicitRequestURLParams(
            mode="url", message="Open?", url="https://example.org", elicitationId="e"
        )
        assert (await handler("Unsolicited", None, form(), None)).action == "cancel"
        with handler.calling():
            for params in [
                url,
                form(properties={"password": {"type": "string"}}),
                form(required=["missing"]),
                form(oneOf=[]),
                form(properties={"a": {"type": "boolean"}, "b": {"type": "boolean"}}),
            ]:
                result = await handler(params.message, None, params, None)
                assert result.action in ("decline", "cancel") and result.content is None
            assert (await handler("\x1b[2J", None, form(), None)).action == "cancel"
            ask.assert_not_called()
            checkbox = form(
                properties={"confirm": {"type": "boolean", "default": True}}, required=["confirm"]
            )
            result = await handler(checkbox.message, None, checkbox, None)
            ask.assert_awaited_once_with("sample", "Read A1?\nAccept sends confirm = true")
            assert result.action == "accept" and result.content == {"confirm": True}
            for value in [True, None, "allow", "", ConnectionError()]:
                ask.return_value = value
                if isinstance(value, Exception):
                    ask.side_effect = value
                assert (await handler(checkbox.message, None, checkbox, None)).action == "cancel"

    asyncio.run(run())


def test_cancel_pending_elicitation():
    async def run():
        started = asyncio.Event()

        async def wait(server, message):
            started.set()
            await asyncio.Future()

        handler = Confirmation("sample", wait)
        with handler.calling():
            pending = asyncio.create_task(handler("Read?", None, form(), None))
            await started.wait()
        assert (await pending).action == "cancel"
        assert not handler.pending
        started.clear()
        with handler.calling():
            pending = asyncio.create_task(handler("Read?", None, form(), None))
            await started.wait()
            pending.cancel()
            with pytest.raises(asyncio.CancelledError):
                await pending
        assert not handler.pending

    asyncio.run(run())


def test_host_requires_attached_interactive_client():
    assert "mcp_confirm" in VIEW_CALLS
    request = AsyncMock(return_value="decline")
    client = SimpleNamespace(headless=True, peer=SimpleNamespace(request=request))
    host = SimpleNamespace(latest_client=lambda: client, awaiting_user=nullcontext)
    view = HostView(host)

    async def run():
        assert await view.mcp_confirm("sample", "Read?") == "cancel"
        request.assert_not_called()
        client.headless = False
        assert await view.mcp_confirm("sample", "Read?") == "decline"
        request.assert_awaited_once_with("mcp_confirm", "sample", "Read?")
        request.return_value = True
        assert await view.mcp_confirm("sample", "Read?") == "cancel"
        request.side_effect = ConnectionError()
        assert await view.mcp_confirm("sample", "Read?") == "cancel"
        host.latest_client = lambda: None
        assert await view.mcp_confirm("sample", "Read?") == "cancel"

    asyncio.run(run())


def test_terminal_confirmation_is_cancel_first():
    pick = AsyncMock(side_effect=[None, Picked("deny"), Picked("allow")])

    @asynccontextmanager
    async def popup(*args, **kwargs):
        yield SimpleNamespace(pick=pick)

    app = object.__new__(PreviewApp)
    app.output = object()
    app.prompt_session = SimpleNamespace(app=SimpleNamespace(style=None))
    app.popup = popup

    async def run():
        for expected in ("cancel", "decline", "accept"):
            assert await app.mcp_confirm("sample", "Read A1?") == expected
        assert pick.call_args.kwargs["title"] == "MCP request: sample"
        assert pick.call_args.kwargs["header"] == "Read A1?"
        assert [item.label for item in pick.call_args.args[0]] == ["Cancel", "Decline", "Accept"]
        app.prompt_session = None
        assert await app.mcp_confirm("sample", "Read A1?") == "cancel"

    asyncio.run(run())
