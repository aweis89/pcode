import asyncio
import os
from types import SimpleNamespace

import pytest

from pcode.host import SessionHost
from pcode.host_protocol import HostEntry, list_hosts
from pcode.quiet_watch import (
    MODEL_SECONDS,
    RESPONDING_SECONDS,
    TOOL_SECONDS,
    QuietWatch,
    quiet_after,
)
from pcode.runtime import RunStatus, TextDelta
from pcode.stream_events import EventTranslator


@pytest.mark.parametrize(
    ("status", "seconds"),
    [
        ("Responding…", RESPONDING_SECONDS),
        ("Waiting for model…", MODEL_SECONDS),
        ("Thinking…", MODEL_SECONDS),
        ("Running command · make test…", TOOL_SECONDS),
        ("Running 3 tools…", TOOL_SECONDS),
        # The retried request can hang like any other.
        ("Retrying · overloaded", MODEL_SECONDS),
        # These already name what is being waited for.
        ("Waiting on command · sleep 600…", None),
        ("Waiting for 2 sub-agents…", None),
        ("Delegating · review…", None),
    ],
)
def test_each_kind_of_work_allows_its_own_silence(status, seconds):
    assert quiet_after(status) == seconds


class Clock:
    """An event loop whose timers fire when the test advances it."""

    def __init__(self, monkeypatch):
        self.now = 0.0
        self.timers = []
        monkeypatch.setattr("asyncio.get_running_loop", lambda: self)

    def time(self):
        return self.now

    def call_later(self, seconds, callback):
        timer = [self.now + seconds, callback, True]
        self.timers.append(timer)

        class Handle:
            def cancel(self):
                timer[2] = False

        return Handle()

    def advance(self, seconds):
        end = self.now + seconds
        while due := [t for t in self.timers if t[2] and t[0] <= end]:
            timer = min(due, key=lambda t: t[0])
            timer[2] = False
            self.now = timer[0]
            timer[1]()
        self.now = end

    @property
    def armed(self):
        return sum(t[2] for t in self.timers)


@pytest.fixture
def clock(monkeypatch):
    return Clock(monkeypatch)


def test_quiet_is_published_once_on_entry_and_once_on_the_next_update(clock):
    published = []
    watch = QuietWatch(lambda: 60, published.append, clock.time)
    watch.begin()
    for _ in range(50):  # A steady stream arms no timer per update.
        clock.advance(2)
        watch.updated()
        assert clock.armed == 1
    assert published == []
    clock.advance(59)
    assert published == []
    clock.advance(300)
    assert len(published) == 1 and published[0] > 0
    watch.updated()
    watch.updated()
    assert published[1:] == [0.0]
    clock.advance(60)
    assert len(published) == 3  # It can fall quiet again.
    watch.end()
    assert published[3:] == [0.0]
    watch.updated()
    watch.restart()
    clock.advance(600)
    assert len(published) == 4 and clock.armed == 0


def test_a_wait_suspends_the_watch_until_the_turn_moves_on(clock):
    published, limit = [], None
    watch = QuietWatch(lambda: limit, published.append, clock.time)
    watch.begin()
    clock.advance(3600)
    assert published == []
    limit = 90
    watch.restart()
    clock.advance(90)
    assert len(published) == 1


def test_the_host_publishes_quiet_turns_without_touching_updated(clock, tmp_path):
    directory = tmp_path / "hosts"
    entry = HostEntry(id="hquiet1", pid=os.getpid(), model="test", workspace=str(tmp_path))
    host = SessionHost(entry, directory)
    host.quiet._clock = clock.time
    host.refresh_session_context = lambda: None  # Reads git on a real loop.

    def saved():
        return list_hosts(directory)[0]

    host.activity.status = "Waiting for model…"
    host.turn_began("Go")
    began = saved().updated
    clock.advance(MODEL_SECONDS)
    assert saved().quiet_since > 0
    assert saved().updated == began  # Still the turn's start.

    host.view.turn_event(RunStatus("Waiting for model…"))
    assert saved().quiet_since > 0  # The same status again is not news.
    host.view.turn_event(TextDelta("Hello"))
    assert saved().quiet_since == 0

    # Waiting on the user is its own state, and answering starts the clock afresh.
    with host.awaiting_user():
        clock.advance(3600)
        assert saved().quiet_since == 0
    clock.advance(MODEL_SECONDS - 1)
    assert saved().quiet_since == 0
    clock.advance(1)
    assert saved().quiet_since > 0

    host.turn_finished()
    assert saved().quiet_since == 0
    host.activity.status = "Thinking…"
    clock.advance(3600)
    assert saved().quiet_since == 0


def test_no_running_loop_is_no_error(tmp_path):
    with pytest.raises(RuntimeError):
        asyncio.get_running_loop()
    QuietWatch(lambda: 1, lambda since: None).begin()


def test_parallel_calls_that_all_wait_keep_the_waits_name():
    translator = EventTranslator(
        runtime=None,  # type: ignore[arg-type]
        context=SimpleNamespace(run_id="r1"),  # type: ignore[arg-type]
        plan_items=[],
        plan_preview=None,
        edit_preview=None,
    )

    def status(*names):
        translator.tools = {str(n): (name, {}, 0.0) for n, name in enumerate(names)}
        return translator.activity().text

    assert status("delegate_task", "delegate_task") == "Delegating…"
    assert status("wait_for_job", "wait_for_job") == "Waiting on command…"
    # Anything else in the mix can show news of its own.
    assert status("delegate_task", "shell") == "Running 2 tools…"
    assert status("shell", "shell") == "Running 2 tools…"
