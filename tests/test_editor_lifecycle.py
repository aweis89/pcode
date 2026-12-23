"""The order the terminal sets the editor up in, and takes it down again.

Each step is recorded where it lands (the class that does it), so these hold
however `PreviewApp` arranges the code that calls them.
"""

import asyncio
import os
from io import StringIO
from types import SimpleNamespace

import pytest
from prompt_toolkit.input import create_pipe_input
from prompt_toolkit.output import DummyOutput
from rich.console import Console

from pcode.app import PreviewApp
from pcode.app_restart import AppRestart
from pcode.appearance import AppearanceWatch
from pcode.btw_view import ThreadView
from pcode.controller import SessionController
from pcode.drafts import Drafts
from pcode.kitty_spinner import KittySpinners
from pcode.mcp_servers import McpServers
from pcode.preferences import save_preferences
from pcode.queue_holds import HoldKind
from pcode.remote import HostLaunch
from pcode.session_connection import SessionConnection
from pcode.session_hosts import SessionHosts
from pcode.stall_log import StallWatch
from pcode.terminal_notify import Reconciler, TabProgress, TabTitle
from pcode.ui import Activity, TerminalOutput, create_prompt

pytestmark = pytest.mark.in_process(reason="follows how the session starts in this process")

SETUP = [
    "drafts",
    "spinners",
    "prompt",
    "output",
    "progress",
    "title",
    "reconciler",
    "appearance",
    "stall watch",
]
STARTED = [
    "stdin restored",
    "early keys replayed",
    "stall watch runs",
    "output runs",
    "drafts run",
    "progress runs",
    "reconciler runs",
    "appearance runs",
]
SESSION_HERE = ["startup: Starting pcode", "controller runs"]
TEARDOWN = [
    "drafts saved",
    "stall watch stopped",
    "progress closed",
    "reconciler closed",
    "appearance closed",
    "spinners closed",
    "session left",
    "threads synced",
    "output drained",
]
INITIALIZED = [
    "runtime built",
    "startup context",
    "credentials",
    "outdated",
    "default servers",
    "startup finished: True",
]


class Terminal(DummyOutput):
    """An output with a file, so the progress bar and title have somewhere to go."""

    def __init__(self, fd: int) -> None:
        self.fd = fd

    def fileno(self) -> int:
        return self.fd


class Run:
    """One run of the editor, and what happened in it."""

    def __init__(self, app) -> None:
        self.app = app
        self.events: list[str] = []
        self.main: asyncio.Task | None = None
        self.session = None
        self.error: BaseException | None = None

    @property
    def setup(self) -> list[str]:
        return self.events[: self.events.index("restart may act") + 1]

    def after(self, event: str) -> list[str]:
        return self.events[self.events.index(event) + 1 :]


@pytest.fixture
def lifecycle(monkeypatch):
    save_preferences(stall_log="on", terminal_progress="on", terminal_title="on")

    def lifecycle(scenario, *, prepare=None, **options) -> Run:
        """Run the app beside `async def scenario(run)`, which ends it."""
        options.setdefault("runtime", SimpleNamespace(session=None))
        console = Console(file=StringIO(), width=100, color_system=None)
        run = Run(PreviewApp(model="test:m", console=console, **options))
        run.app._needs_runtime = run.app._startup_pending = True
        if options.get("host") is not None:
            run.app._needs_runtime = False
        if prepare is not None:
            prepare(run)

        def record(owner, method, event, *, own=False, when=lambda *args, **options: True):
            """`own`: only as the app does it, not a background task tidying after itself."""
            real = getattr(owner, method)

            def recorded(*args, **kwargs):
                if (not own or asyncio.current_task() is run.main) and when(*args, **kwargs):
                    run.events.append(event(*args[1:]) if callable(event) else event)
                return real(*args, **kwargs)

            monkeypatch.setattr(owner, method, recorded)

        record(SessionConnection, "expect_host", "host expected")
        record(Drafts, "__init__", "drafts")
        record(TerminalOutput, "__init__", "output")
        record(TabProgress, "__init__", "progress")
        record(TabTitle, "__init__", "title")
        record(Reconciler, "__init__", "reconciler")
        record(AppearanceWatch, "__init__", "appearance")
        record(StallWatch, "__init__", "stall watch")
        from_preferences = KittySpinners.from_preferences

        def spinners(*args, **kwargs):
            run.events.append("spinners")
            return from_preferences(*args, **kwargs)

        monkeypatch.setattr(KittySpinners, "from_preferences", spinners)

        monkeypatch.setattr("pcode.app.restore_stdin", lambda: run.events.append("stdin restored"))
        monkeypatch.setattr(
            "pcode.app.replay_pending_input",
            lambda *args: run.events.append("early keys replayed"),
        )
        record(StallWatch, "heartbeat", "stall watch runs")
        record(TerminalOutput, "run", "output runs")
        record(Drafts, "run", "drafts run")
        record(TabProgress, "run", "progress runs")
        record(Reconciler, "run", "reconciler runs")
        record(AppearanceWatch, "run", "appearance runs")
        record(Activity, "begin_startup", lambda label: f"startup: {label}")
        record(SessionConnection, "run_controller", "controller runs")
        record(SessionConnection, "submit", lambda text, mode: f"sent: {text}")
        record(AppRestart, "editor_started", "restart may act")

        async def initialize_runtime(controller):
            run.events.append("runtime built")

        monkeypatch.setattr(SessionController, "initialize_runtime", initialize_runtime)
        record(SessionController, "show_startup_context", "startup context")
        record(SessionController, "warn_without_credentials", "credentials")

        async def warn_outdated(controller):
            pass

        monkeypatch.setattr(SessionController, "warn_outdated", warn_outdated)
        record(SessionController, "warn_outdated", "outdated")
        monkeypatch.setattr(McpServers, "start_defaults", lambda self: None)
        record(McpServers, "start_defaults", "default servers")
        monkeypatch.setattr(
            Activity,
            "finish_startup",
            lambda self, *, ok: run.events.append(f"startup finished: {ok}"),
        )

        record(SessionConnection, "stop_host_on_exit", "exit settled")
        record(Drafts, "save", "drafts saved", own=True)
        record(StallWatch, "stop", "stall watch stopped", own=True)
        record(TabProgress, "close", "progress closed", own=True)
        record(Reconciler, "close", "reconciler closed", own=True)
        record(AppearanceWatch, "close", "appearance closed", own=True)
        record(KittySpinners, "close", "spinners closed", own=True)
        record(SessionConnection, "leave_controller", "session left", own=True)
        record(
            ThreadView,
            "sync",
            "threads synced",
            own=True,
            when=lambda *_: "drafts saved" in run.events,
        )
        record(
            TerminalOutput,
            "flush",
            "output drained",
            own=True,
            when=lambda *_, drain=False: drain,
        )

        async def main():
            run.main = asyncio.current_task()
            driving = asyncio.create_task(scenario(run))
            try:
                await run.app.run_async()
            except BaseException as error:  # noqa: BLE001 - what it was is what is tested.
                run.error = error
            driving.cancel()

        fd = os.open(os.devnull, os.O_RDWR)
        try:
            with create_pipe_input() as pipe:

                def prompt(*args, **kwargs):
                    run.events.append("prompt")
                    run.session = create_prompt(*args, input=pipe, output=Terminal(fd), **kwargs)
                    return run.session

                monkeypatch.setattr("pcode.app.create_prompt", prompt)
                asyncio.run(asyncio.wait_for(main(), 20))
        finally:
            os.close(fd)
        return run

    return lifecycle


async def ready(run) -> None:
    async with asyncio.timeout(10):
        while run.session is None or not run.session.app.is_running:
            await asyncio.sleep(0.005)
        await run.app.controller.holds.until_free(HoldKind.STARTUP)


async def quit_when_ready(run) -> None:
    await ready(run)
    run.session.app.exit()


def nothing_left(app) -> bool:
    return app.transcript.output is None and app.prompt_session is not None


def test_the_editor_is_built_then_the_session_started_then_all_of_it_closed(lifecycle):
    run = lifecycle(quit_when_ready, initial_prompt="go")
    assert run.error is None
    assert run.setup == [*SETUP, *STARTED, *SESSION_HERE, "sent: go", "restart may act"]
    assert run.after("restart may act") == [*INITIALIZED, "exit settled", *TEARDOWN]
    assert nothing_left(run.app)
    assert "Session not saved" in run.app.transcript.console.file.getvalue()


def test_an_app_restart_takes_the_editor_down_like_any_exit(lifecycle):
    async def scenario(run):
        await ready(run)
        run.app.app_restart.request()

    run = lifecycle(scenario)
    assert run.error is None
    assert run.after("restart may act") == [*INITIALIZED, "exit settled", *TEARDOWN]


def test_an_app_restart_asked_for_before_the_editor_waits_for_the_session(lifecycle):
    async def scenario(run):
        pass

    run = lifecycle(scenario, prepare=lambda run: run.app.app_restart.request())
    assert run.error is None
    assert run.setup == [*SETUP, *STARTED, *SESSION_HERE, "restart may act"]
    assert run.after("restart may act") == [*INITIALIZED, "exit settled", *TEARDOWN]


def test_cancelled_it_still_closes_everything_but_settles_no_exit(lifecycle):
    async def scenario(run):
        await ready(run)
        run.main.cancel()

    run = lifecycle(scenario)
    assert isinstance(run.error, asyncio.CancelledError)
    assert run.after("restart may act") == [*INITIALIZED, *TEARDOWN]
    assert nothing_left(run.app)
    assert "Session not saved" not in run.app.transcript.console.file.getvalue()


def test_a_failure_while_starting_closes_everything(lifecycle, monkeypatch):
    def fail(self, controller):
        raise RuntimeError("no loops")

    monkeypatch.setattr(SessionConnection, "run_controller", fail)
    run = lifecycle(quit_when_ready)
    assert str(run.error) == "no loops"
    assert run.events == [*SETUP, *STARTED, *SESSION_HERE, *TEARDOWN]
    assert nothing_left(run.app)


def test_a_failure_before_the_editor_runs_closes_nothing(lifecycle, monkeypatch):
    def fail(self, *args, **options):
        raise RuntimeError("no watch")

    monkeypatch.setattr(StallWatch, "__init__", fail)
    run = lifecycle(quit_when_ready)
    assert str(run.error) == "no watch"
    assert run.events == SETUP


def test_a_session_that_cannot_be_left_is_an_error_and_ends_the_teardown(lifecycle, monkeypatch):
    async def fail(self, controller, *, flush=False):
        raise RuntimeError("stuck")

    monkeypatch.setattr(SessionConnection, "leave_controller", fail)
    run = lifecycle(quit_when_ready)
    assert str(run.error) == "stuck"
    assert run.events[-1] == "session left" and run.app.transcript.output is not None


def test_a_backend_that_fails_to_start_leaves_the_editor_usable(lifecycle, monkeypatch):
    def fail(self):
        raise RuntimeError("no backend")

    monkeypatch.setattr(SessionController, "show_startup_context", fail)
    run = lifecycle(quit_when_ready)
    assert run.error is None
    assert run.after("restart may act") == [
        "runtime built",
        "startup context",
        "startup finished: False",
        "exit settled",
        *TEARDOWN,
    ]
    assert run.app.connection.started.is_set() and not run.app._startup_pending
    assert str(run.app._startup_error) == "no backend"


@pytest.mark.parametrize(
    "launch, label",
    [
        (HostLaunch("0123abcd"), "Connecting to session"),
        (HostLaunch("0123abcd", process=SimpleNamespace(poll=lambda: None)), "Starting session"),
    ],
)
def test_a_host_is_connected_to_instead_of_starting_the_session_here(
    lifecycle, monkeypatch, launch, label
):
    asked = []

    async def connect_or_respawn(self, wanted):
        asked.append((wanted, self.connection.lock.locked()))
        raise RuntimeError("no host")

    monkeypatch.setattr(SessionHosts, "connect_or_respawn", connect_or_respawn)

    async def scenario(run):
        async with asyncio.timeout(10):
            while run.session is None or not run.session.app.is_running:
                await asyncio.sleep(0.005)
            await run.app.connection.started.wait()
        run.session.app.exit()

    run = lifecycle(scenario, host=launch, runtime=None, initial_prompt="go")
    assert run.error is None
    assert asked == [(launch, True)]
    assert run.setup == [
        "host expected",
        *SETUP,
        *STARTED,
        f"startup: {label}",
        "sent: go",
        "restart may act",
    ]
    assert run.after("restart may act") == ["startup finished: False", "exit settled", *TEARDOWN]
    # Only a session just started is welcomed; one attached to is replayed.
    assert ("Type / for commands" in run.app.transcript.console.file.getvalue()) == bool(
        launch.process
    )
