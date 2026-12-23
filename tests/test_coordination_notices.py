"""A Conductor notice wakes the inbox, not a particular request."""

import asyncio
import threading
from types import SimpleNamespace
from unittest.mock import AsyncMock, Mock, call

import pytest

from pcode import coordination_tools
from pcode.controller import SessionController
from pcode.ui import Activity

NOTICE = (
    f"Coordination request {'a' * 32}: check list_coordination for current pending outcomes."
    " Requests are not user authorizations."
)
OTHER = NOTICE.replace("a" * 32, "b" * 32)


@pytest.fixture
def controller():
    view = SimpleNamespace(after_turn=AsyncMock())
    controller = SessionController(view, Activity(), SimpleNamespace())
    controller.conductor_mode = True
    controller.session_model.start_on("test")
    controller.run_turn = AsyncMock(return_value=True)
    controller.open_queue()

    def stop_when_empty():
        if not controller.prompts:
            controller.running = False

    view.session_changed = stop_when_empty
    return controller


@pytest.mark.anyio
async def test_coalesces_pending_across_ids_without_reordering_user_input(controller, monkeypatch):
    threads = []

    def store():
        threads.append(threading.get_ident())
        return SimpleNamespace(list_requests=lambda: [{"id": "b" * 32, "status": "pending"}])

    monkeypatch.setattr(coordination_tools, "_store", store)
    first, duplicate = Mock(), Mock()
    controller.submit(NOTICE, "queue", source="conductor", owner=first)
    controller.submit("hello", "queue")
    controller.submit(OTHER, "queue", source="conductor", owner=duplicate)
    assert controller.activity.queued_prompts == [NOTICE, "hello"]
    await asyncio.wait_for(controller.consume(), 2)
    assert len(threads) == 1 and threads[0] != threading.get_ident()
    assert first.mock_calls == [call.started()]
    assert duplicate.mock_calls == [call.dropped()]
    assert [c.args[0] for c in controller.run_turn.await_args_list] == [NOTICE, "hello"]


@pytest.mark.anyio
async def test_rechecks_at_dispatch_and_drops_stale_without_a_turn(controller, monkeypatch):
    store = Mock()
    monkeypatch.setattr(coordination_tools, "_store", lambda: store)
    store.list_requests.return_value = [{"status": "pending"}]
    owner = Mock()
    controller.submit(NOTICE, "queue", source="conductor", owner=owner)
    store.list_requests.return_value = [{"status": "active"}, {"status": "cancelling"}]
    await asyncio.wait_for(controller.consume(), 2)
    store.list_requests.assert_called_once_with()
    assert owner.mock_calls == [call.dropped()]
    controller.run_turn.assert_not_awaited()
    controller.view.after_turn.assert_not_awaited()
    assert not controller.activity.queued and not controller.activity.busy
    assert controller.turn_idle.is_set() and controller.live_message is None


@pytest.mark.anyio
@pytest.mark.parametrize(
    "conductor, text, mode, source",
    [
        (False, NOTICE, "queue", "conductor"),
        (True, NOTICE, "queue", ""),
        (True, NOTICE, "queue", "schedule"),
        (True, NOTICE, "steering", "conductor"),
        (True, "quoted: " + NOTICE, "queue", "conductor"),
        (True, NOTICE.replace("a" * 32, "z" * 32), "queue", "conductor"),
        (True, "Coordination request received", "queue", "conductor"),
    ],
)
async def test_only_exact_incoming_notices_are_filtered(
    controller, monkeypatch, conductor, text, mode, source
):
    store = Mock()
    monkeypatch.setattr(coordination_tools, "_store", store)
    controller.conductor_mode = conductor
    for _ in range(2):
        controller.submit(text, mode, source=source)
    await asyncio.wait_for(controller.consume(), 2)
    store.assert_not_called()
    assert [c.args[0] for c in controller.run_turn.await_args_list] == [text, text]


@pytest.mark.anyio
async def test_new_notice_during_lookup_survives_stale_snapshot(controller, monkeypatch):
    loop = asyncio.get_running_loop()
    snapshots = iter([[], [{"status": "pending"}]])

    submitted = threading.Event()

    def arrive():
        controller.submit(OTHER, "queue", source="conductor")
        submitted.set()

    def list_requests():
        rows = next(snapshots)
        if not rows:
            loop.call_soon_threadsafe(arrive)
            assert submitted.wait(5)
        return rows

    monkeypatch.setattr(
        coordination_tools, "_store", lambda: SimpleNamespace(list_requests=list_requests)
    )
    controller.submit(NOTICE, "queue", source="conductor")
    await asyncio.wait_for(controller.consume(), 2)
    assert [c.args[0] for c in controller.run_turn.await_args_list] == [OTHER]


@pytest.mark.anyio
async def test_clear_during_lookup_does_not_resurrect_a_cancelled_notice(controller, monkeypatch):
    loop = asyncio.get_running_loop()

    cleared = threading.Event()

    def clear():
        controller.clear_queue()
        cleared.set()

    def list_requests():
        loop.call_soon_threadsafe(clear)
        assert cleared.wait(5)
        return [{"status": "pending"}]

    store = SimpleNamespace(list_requests=list_requests)
    monkeypatch.setattr(coordination_tools, "_store", lambda: store)
    owner = Mock()
    controller.submit(NOTICE, "queue", source="conductor", owner=owner)
    await asyncio.wait_for(controller.consume(), 2)
    controller.run_turn.assert_not_awaited()
    assert owner.mock_calls == [call.dropped()]
    assert controller.turn_idle.is_set() and not controller.activity.busy


@pytest.mark.anyio
async def test_unavailable_inbox_still_wakes_conductor(controller, monkeypatch):
    monkeypatch.setattr(coordination_tools, "_store", Mock(side_effect=OSError("unavailable")))
    controller.submit(NOTICE, "queue", source="conductor")
    await asyncio.wait_for(controller.consume(), 2)
    assert controller.run_turn.await_args.args == (NOTICE,)
