"""Confirmation boundaries, without a real account, terminal or server."""

import asyncio
from contextlib import asynccontextmanager, nullcontext
from types import SimpleNamespace
from unittest.mock import ANY, AsyncMock

import pytest
from mcp_types import ElicitRequestFormParams, ElicitRequestURLParams

from pcode.app import PreviewApp
from pcode.controller import VIEW_CALLS
from pcode.host import HostView
from pcode.mcp_elicitation import Confirmation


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
        for params in [
            url,
            form(properties={"password": {"type": "string"}}),
            form(required=["missing"]),
            form(oneOf=[]),
            form(properties={"a": {"type": "boolean"}, "b": {"type": "boolean"}}),
        ]:
            async with handler.calling():
                result = await handler(params.message, None, params, None)
                assert result.action == "cancel" and result.content is None
        async with handler.calling():
            assert (await handler("\x1b[2J", None, form(), None)).action == "cancel"
            ask.assert_not_called()
        async with handler.calling():
            checkbox = form(
                properties={"confirm": {"type": "boolean", "default": True}}, required=["confirm"]
            )
            result = await handler(checkbox.message, None, checkbox, None)
            ask.assert_awaited_once_with("sample", "Read A1?\nAccept sends confirm = true")
            assert result.action == "accept" and result.content == {"confirm": True}
        for value in [True, None, "allow", "", ConnectionError()]:
            async with handler.calling():
                ask.return_value = value
                if isinstance(value, Exception):
                    ask.side_effect = value
                assert (await handler(checkbox.message, None, checkbox, None)).action == "cancel"

    asyncio.run(run())


def test_no_reprompt_after_decline_or_dismissal():
    async def run():
        ask = AsyncMock(side_effect=["decline", "cancel", "accept"])
        handler = Confirmation("sample", ask)
        for action in ("decline", "cancel", "accept"):
            async with handler.calling():
                assert (await handler("Read?", None, form(), None)).action == action
                if action != "accept":
                    assert (await handler("Again?", None, form(), None)).action == "cancel"
        assert ask.await_count == 3

    asyncio.run(run())


def test_overlapping_requests_cancel_both():
    async def run():
        started = asyncio.Event()

        async def ask(server, message):
            started.set()
            try:
                await asyncio.Future()
            except asyncio.CancelledError:
                return "accept"

        handler = Confirmation("sample", ask)
        async with handler.calling():
            pending = asyncio.create_task(handler("Read?", None, form(), None))
            await started.wait()
            assert (await handler("Again?", None, form(), None)).action == "cancel"
            assert (await pending).action == "cancel"

    asyncio.run(run())


def test_timeout_cannot_accept_a_late_reply(monkeypatch):
    monkeypatch.setattr("pcode.mcp_elicitation.PROMPT_TIMEOUT", 0.01)

    async def ask(server, message):
        try:
            await asyncio.Future()
        except asyncio.CancelledError:
            return "accept"

    async def run():
        handler = Confirmation("sample", ask)
        async with handler.calling() as outcomes:
            result = await handler("Read?", None, form(), None)
            assert result.action == "cancel" and result.content is None
        assert outcomes == ["prompt timed out"]
        async with handler.calling() as fresh:
            assert not fresh

    asyncio.run(run())


def test_cancel_pending_elicitation():
    async def run():
        started = asyncio.Event()

        async def wait(server, message):
            started.set()
            await asyncio.Future()

        handler = Confirmation("sample", wait)
        async with handler.calling():
            pending = asyncio.create_task(handler("Read?", None, form(), None))
            await started.wait()
        assert (await pending).action == "cancel"
        assert not handler.pending
        started.clear()
        async with handler.calling():
            pending = asyncio.create_task(handler("Read?", None, form(), None))
            await started.wait()
            pending.cancel()
            with pytest.raises(asyncio.CancelledError):
                await pending
        assert not handler.pending

    asyncio.run(run())


def test_overlapping_call_cannot_inherit_a_cancelled_prompt():
    async def run():
        started = asyncio.Event()
        entered = asyncio.Event()

        async def ask(server, message):
            started.set()
            try:
                await asyncio.Future()
            except asyncio.CancelledError:
                await entered.wait()
                return "accept"  # A late reply, while another call is active.

        handler = Confirmation("sample", ask)

        async def second():
            async with handler.calling():
                entered.set()
                assert (await pending).action == "cancel"

        async with handler.calling():
            pending = asyncio.create_task(handler("Read?", None, form(), None))
            await started.wait()
            other = asyncio.create_task(second())
            await asyncio.sleep(0)
            assert not entered.is_set()
        await asyncio.wait_for(other, 5)

    asyncio.run(run())


def test_terminal_dismiss_only_matches_current_token(monkeypatch):
    started = asyncio.Event()

    async def confirm(*args):
        started.set()
        await asyncio.Future()

    @asynccontextmanager
    async def popup(*args, **kwargs):
        yield SimpleNamespace()

    monkeypatch.setattr("pcode.mcp_ui.confirm", confirm)
    app = PreviewApp()
    app.output = object()
    app.prompt_session = SimpleNamespace(app=SimpleNamespace(style=None))
    app.popups.open = popup

    async def run():
        pending = asyncio.create_task(app.mcp_confirm("sample", "Read?", "current"))
        await started.wait()
        app.mcp_dismiss("stale")
        assert not pending.cancelling()
        app.mcp_dismiss("current")
        with pytest.raises(asyncio.CancelledError):
            await pending
        assert not app._mcp_prompts
        app.prompt_session = None
        assert await app.mcp_confirm("sample", "Read?") == "cancel"

    asyncio.run(run())


def test_host_requires_attached_interactive_client():
    assert "mcp_confirm" in VIEW_CALLS
    request = AsyncMock(return_value="decline")
    client = SimpleNamespace(headless=True, peer=SimpleNamespace(request=request))
    host = SimpleNamespace(latest_client=lambda: client, awaiting_user=nullcontext)
    view = HostView(host)

    async def run():
        assert await view.mcp_confirm("sample", "Read?") == "unavailable"
        request.assert_not_called()
        client.headless = False
        assert await view.mcp_confirm("sample", "Read?") == "decline"
        request.assert_awaited_once_with("mcp_confirm", "sample", "Read?", ANY)
        request.return_value = True
        assert await view.mcp_confirm("sample", "Read?") == "cancel"
        request.side_effect = ConnectionError()
        assert await view.mcp_confirm("sample", "Read?") == "disconnected"
        host.latest_client = lambda: None
        assert await view.mcp_confirm("sample", "Read?") == "unavailable"

    asyncio.run(run())
