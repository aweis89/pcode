"""A terminal changing which process runs its session, and everything that can go wrong on the way.

Moving into a host, restarting a host, switching and detaching all promise two things:

- nothing typed is lost or sent twice, and
- a turn never runs in two places, nor an interrupted one in none.

Each test drives a whole `PreviewApp` through a `Stage`: hosts run in this event
loop over real sockets, and a scenario stops a move at one await point (`hold`),
does something there, and lets it go on. Nothing here sleeps to win a race.

What the tests read of the terminal's private state is behind the helpers below,
so moving that state elsewhere means editing them, not the tests.
"""

import asyncio
import os
import sqlite3
import threading
from contextlib import contextmanager
from io import StringIO

import pytest
from filelock import FileLock
from prompt_toolkit.input import create_pipe_input
from prompt_toolkit.output import DummyOutput
from rich.console import Console
from test_session_host import Script, asked, local_app, start_host, stop_host
from test_session_host import host_dir as host_dir

from pcode.app import PreviewApp
from pcode.controller import SessionController
from pcode.host_protocol import LINE_LIMIT, host_log_path, socket_path
from pcode.queue_holds import HoldKind
from pcode.remote import HostError, HostLaunch, SessionUnreachable, request_host
from pcode.session_connection import Exit, State
from pcode.sessions import SavedSession, is_open
from pcode.ui import create_prompt

pytestmark = pytest.mark.in_process("chooses for itself which process runs the session")

A, B = "aaaa1111", "bbbb2222"
TIMEOUT = 15.0  # Only a failing test waits this long.


# --- The terminal's private state ---


def flags(app) -> set[str]:
    """What the terminal says it is in the middle of, or on its way out for."""
    connection = app.connection
    named = {
        State.HANDED_OVER: "moved_to_host",
        State.REPLACING: "restarting",
        State.RECONNECTING: "reconnecting",
        Exit.STOP_HOST: "host_stopped",
        Exit.DETACH: "detach_requested",
        Exit.ENDED: "session_over",
        Exit.APP_RESTART: "app_restart_requested",
    }
    held = {named[value] for value in (connection.state, connection.exit) if value in named}
    if connection.move_when_idle:
        held.add("host_when_idle")
    if connection.lock.locked():
        held.add("moving")
    return held


def previous_of(app) -> tuple[str | None, str | None]:
    """Where `/attach -` goes: the host shown before, and its conversation."""
    return app.connection.previous.host, app.connection.previous.session


def shows(app) -> str:
    """The host this terminal shows, or "here" for a session in its own process."""
    return app.runtime.id if app.hosted else "here"


def held_here(app) -> bool:
    """Whether a session in this process is stopped for a move, holding its queue back."""
    return app.controller.holds.held(HoldKind.MOVE)


def waiting_here(app) -> list[str]:
    return list(app.activity.queued_prompts)


def tidies_worktree(app) -> bool:
    """Whether the process exit asks about (and may remove) the session's worktree.

    As `_run_cli` and `_leave_host` decide it: a host left running keeps its own.
    """
    return app.connection.tidies_worktree


def stopped_its_host(app) -> bool:
    return app.connection.exit is Exit.STOP_HOST


def quit_now(app) -> None:
    """Exit as `/quit` does, whatever the session is doing."""
    app.running = False
    app.prompt_session.app.exit()


# --- The stage ---


class Hold:
    """One call stopped at its start until `go`; then it runs, or raises `error`."""

    def __init__(self, error: BaseException | None = None) -> None:
        self.reached = asyncio.Event()
        self.released = asyncio.Event()
        self.error = error
        self.calls = 0

    def go(self) -> None:
        self.released.set()

    async def wait(self) -> None:
        self.calls += 1
        if self.calls > 1:
            return
        self.reached.set()
        await self.released.wait()
        if self.error is not None:
            raise self.error


class Process:
    """What `spawn_host` returns for a host of the stage's: killing it stops it, tidily."""

    pid = os.getpid()

    def __init__(self, stage: "Stage", identity: str) -> None:
        self.stage, self.identity = stage, identity
        self.returncode: int | None = None
        self.killed = False
        self.gone = threading.Event()

    def poll(self) -> int | None:
        return self.returncode

    def exited(self, status: int) -> None:
        self.returncode = status
        self.gone.set()

    def kill(self) -> None:
        self.killed = True
        if (host := self.stage.hosts.get(self.identity)) is not None:
            self.stage.loop.call_soon_threadsafe(host.stop)
        # Else it is still booting, and `Stage._boot` ends it.

    terminate = kill  # Its worktree is not the stage's to make, or tidy.

    def wait(self) -> int:
        assert self.gone.wait(TIMEOUT), "the killed host never went"
        return self.returncode


class Stage:
    """One terminal, the hosts it can reach, and a record of who was asked what."""

    def __init__(self, tmp_path, monkeypatch) -> None:
        self.tmp_path, self.monkeypatch = tmp_path, monkeypatch
        self.loop = asyncio.get_running_loop()
        self.output = StringIO()
        self.script = Script()  # The terminal's own model.
        self.scripts: dict[str, Script] = {}
        self.hosts: dict = {}
        self.gone: dict[str, asyncio.Event] = {}
        self.processes: dict[str, Process] = {}
        self.names = iter(["cccc3333", "dddd4444", "eeee5555", "ffff6666"])
        self.saved = None
        self.local: SavedSession | None = None  # The conversation, when it began in the terminal.
        self.app = None
        self.entered: list[str] = []
        self.leaving: asyncio.Task | None = None
        self._watching: list[asyncio.Task] = []
        self._holds: list[Hold] = []
        self._booting = 0
        # What the next `spawn_host` does instead of starting a host that works.
        self.spawn_error: Exception | None = None
        self.stillborn = False
        self.successors = True
        # Run in the loop as a host starts, before it opens the session.
        self.on_boot = None
        monkeypatch.setattr("pcode.remote.spawn_host", self.spawn_host)
        monkeypatch.setattr("pcode.remote.wait_for_exit", self.wait_for_exit)
        # Every host here is on the code installed now, which its entry leaves blank.
        monkeypatch.setattr("pcode.host_protocol.code_fingerprint", lambda: "")

    # Hosts

    async def host(self, identity: str, saved=None, carried=None):
        script = self.scripts.setdefault(identity, Script())
        host = await start_host(identity, self.tmp_path, script, saved, carried)
        self.hosts[identity] = host
        self.gone[identity] = asyncio.Event()
        self._watching.append(asyncio.create_task(self._serve(host)))
        return host

    async def _serve(self, host) -> None:
        """What `pcode.host.main` does once its host is told to stop."""
        await host.stopped.wait()
        session_id = host.entry.session_id
        await stop_host(host)
        identity = host.entry.id
        if (process := self.processes.get(identity)) is not None:
            process.exited(-9 if process.killed else 0)
        if host.successor is not None:
            log = host_log_path(host.successor)
            log.parent.mkdir(exist_ok=True)
            log.touch()
        self.gone[identity].set()
        if host.successor is None:
            return
        if not self.successors:
            log.unlink()  # As one that could not be spawned.
            if host.carry:
                from pcode.host_protocol import host_dir
                from pcode.remote import write_carry

                write_carry(host.carry, host.successor, host_dir())
            return
        with self.booting():
            if self.on_boot is not None:
                await self.on_boot(host.successor)
            saved = SavedSession.open(session_id, self.sessions, fork_if_open=True)
            await self.host(host.successor, saved, host.carry)

    @contextmanager
    def booting(self):
        self._booting += 1
        try:
            yield
        finally:
            self._booting -= 1

    def at_rest(self) -> bool:
        """No host is starting, nor on its way out."""
        stopping = (name for name, host in self.hosts.items() if host.stopped.is_set())
        return not self._booting and all(self.gone[name].is_set() for name in stopping)

    async def wait_for_exit(self, pid: int, timeout: float = 30.0) -> bool:
        """Every host has this process's pid: the one meant is the one shown or stopping."""
        stopping = [name for name, host in self.hosts.items() if host.stopped.is_set()]
        for name in {shows(self.app), *stopping} & set(self.gone):
            await asyncio.wait_for(self.gone[name].wait(), TIMEOUT)
            if shows(self.app) == name:  # Its going has reached this terminal too.
                await self.until(lambda: self.app.runtime.lost)
        return True

    def spawn_host(self, *, resume=None, session_dir=None, fork=False, **options):
        """Runs on a worker thread, as the real one does."""
        return asyncio.run_coroutine_threadsafe(self._spawn(resume, fork), self.loop).result(
            TIMEOUT
        )

    async def _spawn(self, resume, fork):
        if self.on_boot is not None:
            await self.on_boot(None)
        if self.spawn_error is not None:
            raise self.spawn_error
        identity = next(self.names)
        process = self.processes[identity] = Process(self, identity)
        log = self.tmp_path / f"{identity}.log"
        if self.stillborn:
            log.write_text("no provider key\n")
            process.exited(1)
        else:
            # The caller has the process at once, and the host comes up on its own.
            self._watching.append(asyncio.create_task(self._boot(process, resume, fork)))
        return identity, process, log

    async def _boot(self, process, resume, fork) -> None:
        with self.booting():
            await asyncio.sleep(0)
            if process.killed:
                process.exited(-9)
                return
            saved = None
            if resume:
                # Copied when something still holds it, as `pcode.host --resume` does.
                saved = SavedSession.open(resume, self.sessions, fork=fork, fork_if_open=not fork)
            host = await self.host(process.identity, saved)
            if process.killed:
                host.stop()

    @property
    def sessions(self):
        return self.tmp_path / "sessions"

    # Watching

    async def until(self, predicate) -> None:
        async with asyncio.timeout(TIMEOUT):
            while not predicate():
                if self.leaving is not None and self.leaving.done():
                    self.leaving.result()
                await asyncio.sleep(0.005)

    def shown(self) -> str:
        """The transcript as one line: notes wrap and carry a gutter."""
        return " ".join(self.output.getvalue().replace("▎", "").split())

    async def seen(self, text: str) -> None:
        try:
            await self.until(lambda: text in self.shown())
        except TimeoutError:
            raise TimeoutError(f"never shown: {text!r}\n{self.output.getvalue()}") from None

    def owner(self) -> str | None:
        """Who holds the conversation: a host, "here", "another process" or nobody."""
        directory = self.saved.directory
        here = self.local
        holders = ["here"] if here is not None and here.lock.is_locked else []
        for identity, host in self.hosts.items():
            session = host.controller.runtime.session
            if session is not None and session.directory == directory and session.lock.is_locked:
                holders.append(identity)
        assert len(holders) <= 1, f"one conversation, held by {holders}"
        if holders:
            return holders[0]
        return "another process" if is_open(directory) else None

    def asked(self) -> dict[str, list[str]]:
        """Every prompt each model was sent, in order, for those sent any."""
        every = {"here": self.script, **self.scripts}
        return {name: asked(script) for name, script in every.items() if script.requests}

    def copies(self) -> int:
        """How many conversations there are: a second one is a fork nobody asked for."""
        return len([path for path in self.sessions.iterdir() if path.is_dir()])

    # The terminal

    async def open(self, *, on: str | HostLaunch | None = None):
        """Start the terminal: on host `on`, or running its session itself."""
        if on is None:
            self.app = local_app(self.tmp_path, self.script, self.output)
        else:
            self.app = PreviewApp(
                model="function:script",
                workspace=self.tmp_path,
                session_dir=self.sessions,
                host=on if isinstance(on, HostLaunch) else HostLaunch(on),
                console=Console(file=self.output, color_system=None, width=160),
            )
        self.app.typed.send_mode = "queue"
        self.leaving = asyncio.create_task(self.app.run_async())
        app = self.app
        await self.until(
            lambda: app.prompt_session is not None and app.prompt_session.app.is_running
        )
        return app

    async def type(self, *lines: str) -> None:
        """Type each line and press Enter; returns once the editor has sent it on."""
        for line in lines:
            count = len(self.entered)
            self.pipe.send_text(line + "\r")
            await self.until(lambda count=count: len(self.entered) > count)
            assert self.entered[-1] == line

    def fate(self, text: str) -> list[str]:
        """What became of a prompt: each model asked it, or that the user was shown it.

        Empty is lost, more than one is sent twice.
        """
        sent = [name for name, prompts in self.asked().items() for p in prompts if p == text]
        named = (
            text in self.shown().replace(f"▌ {text}", "")
            or text in self.app.prompt_session.default_buffer.text
        )
        return sent or (["shown"] if named else [])

    async def settled(self) -> None:
        """Whatever was already on its way has arrived: loop, sockets and worker threads.

        For showing that nothing more happens, never for waiting on what should.
        """
        for _ in range(3):
            await asyncio.gather(*(asyncio.to_thread(int) for _ in range(8)))
            for _ in range(20):
                await asyncio.sleep(0)
            await self.until(self.at_rest)
        for host in list(self.hosts.values()):
            if not host.stopped.is_set():
                await request_host(host.entry, "peek")
        if self.app is not None and self.app.transcript.output is not None:
            await self.app.output.flush()  # What the terminal says is printed in batches.

    async def finished_session(self) -> SavedSession:
        """A saved conversation nobody has open."""
        self.saved = SavedSession.create("function:script", self.tmp_path, self.sessions)
        self.saved.close()
        return self.saved

    async def left(self) -> None:
        """Wait until the terminal has exited."""
        await asyncio.wait_for(asyncio.shield(self.leaving), TIMEOUT)

    async def leaves_past(self, hold: Hold) -> None:
        """The terminal exits with a call held; one that waits for that call is let past it."""
        await asyncio.wait([self.leaving], timeout=2)
        hold.go()
        await self.left()

    async def idle(self) -> None:
        await self.until(lambda: not self.app.activity.busy and not waiting_here(self.app))

    async def say(self, text: str) -> None:
        """One whole turn; the first saves the session."""
        await self.type(text)
        await self.seen(f"Echo: {text}")
        await self.idle()
        if self.saved is None:
            if self.app.hosted:
                self.saved = self.hosts[shows(self.app)].controller.runtime.session
            else:
                self.saved = self.local = self.app.runtime.session

    async def mid_turn(self) -> None:
        """A turn waiting on the model with a message queued behind it."""
        await self.say("hello")
        script = self.scripts[shows(self.app)] if self.app.hosted else self.script
        await self.type("hang on")
        await self.until(lambda: "hang on" in script.gates)
        await self.type("queued before")
        await self.until(lambda: "queued before" in waiting_here(self.app))

    async def finish_in(self, identity: str) -> None:
        """Let the interrupted turn end wherever it runs now."""
        script = self.script if identity == "here" else self.scripts[identity]
        await self.until(lambda: asked(script)[-1:] == ["hang on"])
        script.release("hang on")

    async def has_run(self, identity: str, prompt: str) -> None:
        """The host was asked `prompt` last, whether or not a terminal watches it."""
        await self.until(lambda: asked(self.scripts[identity])[-1:] == [prompt])

    async def moving(self, hold: Hold) -> None:
        """Wait until the move under way has reached `hold`."""
        async with asyncio.timeout(TIMEOUT):
            await hold.reached.wait()

    # Injecting

    def _hold(self, error: BaseException | None = None) -> Hold:
        self._holds.append(Hold(error))
        return self._holds[-1]

    def hold(self, owner, name: str, *, when=None, error: BaseException | None = None) -> Hold:
        """Stop the first call of async `owner.name` (that `when` accepts) at its start."""
        hold = self._hold(error)
        real = getattr(owner, name)

        async def held(*args, **kwargs):
            if when is None or when(*args, **kwargs):
                await hold.wait()
            return await real(*args, **kwargs)

        self.monkeypatch.setattr(owner, name, held)
        return hold

    def fail_once(self, owner, name: str) -> None:
        """The next call of plain `owner.name` raises; those after it are the real ones."""
        real = getattr(owner, name)

        def failing(*args, **kwargs):
            setattr(owner, name, real)
            raise RuntimeError(f"{name} failed")

        self.monkeypatch.setattr(owner, name, failing)

    def hold_boot(self) -> Hold:
        """Stop the next host as it starts, before it opens the session."""
        hold = self._hold()

        async def on_boot(identity):
            await hold.wait()

        self.on_boot = on_boot
        return hold

    def hold_step(self, step: str) -> Hold:
        """Stop a move into a host at one of its await points, in the order it reaches them."""
        from pcode import remote

        app = self.app
        if step == "stop naming":
            return self.hold(app.controller.names, "stop_naming")
        if step == "spawn":
            return self.hold_boot()
        if step == "connect":
            return self.hold(remote, "wait_for_host")
        if step == "let go":
            return self.hold(
                app.connection,
                "leave_controller",
                when=lambda c, **_: isinstance(c, SessionController),
            )
        assert step == "catch up", step
        return self.hold(remote.RemoteController, "start")

    async def close(self) -> None:
        for hold in self._holds:
            hold.go()
        if self.leaving is not None and not self.leaving.done():
            self.app.connection.exit = Exit.DETACH
            editor = self.app.prompt_session.app
            if editor.is_running and not editor.future.done():
                quit_now(self.app)
            await asyncio.wait([self.leaving], timeout=TIMEOUT)
        async with asyncio.timeout(TIMEOUT):
            # A host stopped here may be one whose successor is yet to start.
            while self._booting or not all(task.done() for task in self._watching):
                for host in list(self.hosts.values()):
                    host.stop()
                await asyncio.sleep(0.005)
        for task in self._watching:
            task.result()  # A host of the stage's own that broke fails the test.
        if self.leaving is not None:
            assert self.leaving.done(), "the terminal never exited"
            self.leaving.result()
        if self.app is not None:
            close = getattr(self.app.runtime, "close", None)
            if close is not None:
                close()
        if self.saved is not None:
            self.saved.close()


@pytest.fixture
def play(tmp_path, monkeypatch, host_dir):
    """Run one scenario, `async def scenario(stage)`, and take its hosts down after."""
    # Every step store syncs to disk as it opens, most of each test's time; no test here
    # pulls the plug.
    connect = sqlite3.connect

    def unsynced(*args, **options):
        connection = connect(*args, **options)
        connection.execute("PRAGMA synchronous=OFF")
        return connection

    monkeypatch.setattr(sqlite3, "connect", unsynced)

    def play(scenario) -> None:
        async def run():
            stage = Stage(tmp_path, monkeypatch)
            with create_pipe_input() as pipe:
                stage.pipe = pipe

                def prompt(*args, on_submit, on_command, **options):
                    def recorded(send):
                        def entered(text):
                            send(text)
                            stage.entered.append(text.strip())

                        return entered

                    return create_prompt(
                        *args,
                        input=pipe,
                        output=DummyOutput(),
                        on_submit=recorded(on_submit),
                        on_command=recorded(on_command),
                        **options,
                    )

                monkeypatch.setattr("pcode.app.create_prompt", prompt)
                try:
                    await scenario(stage)
                finally:
                    await stage.close()

        asyncio.run(asyncio.wait_for(run(), 60))

    return play


# The await points of a move into a host, in the order it reaches them.
STEPS = ["stop naming", "spawn", "connect", "let go", "catch up"]
# Who holds the session while a move waits there: nobody, for the moment between.
HOLDER = {"stop naming": "here", "spawn": None}
MOVED = {
    "here": ["hello", "hang on"],
    "cccc3333": ["hang on", "queued before", "typed during"],
}


# --- Moving a session that runs here into a host ---


@pytest.mark.parametrize("step", STEPS)
def test_a_prompt_typed_at_any_point_of_a_move_follows_the_session_once(play, step):
    async def scenario(stage):
        app = await stage.open()
        await stage.mid_turn()
        hold = stage.hold_step(step)
        await stage.type("/detach")
        await stage.moving(hold)
        await stage.until(stage.at_rest)  # Spawned, the host is still coming up.
        assert stage.owner() == HOLDER.get(step, "cccc3333")
        await stage.type("typed during")
        hold.go()
        await stage.seen("Moved mid-turn; continuing in the background host cccc3333")
        await stage.finish_in("cccc3333")
        await stage.seen("Echo: typed during")
        assert stage.asked() == MOVED
        assert stage.owner() == shows(app) == "cccc3333"
        assert flags(app) == set() and not tidies_worktree(app)
        assert stage.copies() == 1

    play(scenario)


def test_commands_typed_during_a_move_run_once_each_where_they_belong(play):
    """The session's own go to the host in their place; the terminal's run here."""

    async def scenario(stage):
        app = await stage.open()
        await stage.mid_turn()
        ran = []
        run_command = app.run_command

        async def recording(text, **options):
            ran.append(text)
            await run_command(text, **options)

        app.run_command = recording
        hold = stage.hold_step("let go")
        await stage.type("/detach")
        await stage.moving(hold)
        await stage.type("/rename a better name", "typed during", "/help")
        hold.go()
        await stage.seen("Moved mid-turn")
        await stage.finish_in("cccc3333")
        await stage.seen("Echo: typed during")
        await stage.until(lambda: "/help" in ran)
        assert ran == ["/detach", "/help"]
        assert stage.asked() == MOVED
        renamed = stage.hosts["cccc3333"].controller.runtime.session.info
        assert renamed.name == "a better name"

    play(scenario)


def fail_to_spawn(stage):
    stage.spawn_error = OSError("no room for a host")
    return "no room for a host"


def die_before_the_welcome(stage):
    stage.stillborn = True
    return "The session host exited during startup (status 1)"


def never_answer(stage):
    async def wait_for_host(*args, **options):
        raise HostError("the host never answered")

    stage.monkeypatch.setattr("pcode.remote.wait_for_host", wait_for_host)
    return "the host never answered"


@pytest.mark.parametrize("fail", [fail_to_spawn, die_before_the_welcome, never_answer])
def test_a_move_that_fails_leaves_everything_here_and_can_be_tried_again(play, fail):
    async def scenario(stage):
        app = await stage.open()
        await stage.mid_turn()
        with stage.monkeypatch.context() as patched:
            stage.monkeypatch, everywhere = patched, stage.monkeypatch
            why = fail(stage)
            hold = stage.hold_boot()
            await stage.type("/detach")
            await stage.moving(hold)
            await stage.type("typed during")
            hold.go()
            await stage.seen("so it carries on here: " + why)
            stage.monkeypatch = everywhere
        assert stage.owner() == shows(app) == "here"
        assert flags(app) == set() and not held_here(app) and tidies_worktree(app)
        # A host that did start was killed: it must not run the turn beside this one.
        assert all(process.poll() is not None for process in stage.processes.values())
        await stage.finish_in("here")
        await stage.seen("Echo: typed during")
        await stage.idle()
        ran_here = ["hello", "hang on", "hang on", "queued before", "typed during"]
        assert stage.asked() == {"here": ran_here}

        stage.spawn_error, stage.stillborn = None, False
        await stage.type("/detach")
        await stage.seen("Moved to background session")
        await stage.type("after the move")
        await stage.seen("Echo: after the move")
        assert stage.asked() == {"here": ran_here, shows(app): ["after the move"]}
        assert stage.owner() == shows(app) != "here" and stage.copies() == 1

    play(scenario)


def test_a_move_that_fails_before_letting_the_session_go_carries_on_here(play):
    async def scenario(stage):
        app = await stage.open()
        await stage.mid_turn()
        hold = stage.hold_step("stop naming")
        hold.error = RuntimeError("naming would not stop")
        await stage.type("/detach")
        await stage.moving(hold)
        hold.go()
        await stage.finish_in("here")
        await stage.seen("Echo: queued before")
        assert stage.asked() == {"here": ["hello", "hang on", "hang on", "queued before"]}
        assert stage.owner() == "here" and flags(app) == set() and not stage.hosts

    play(scenario)


@pytest.mark.parametrize("step", ["stop naming", "connect"])
def test_quitting_before_the_host_has_the_session_leaves_it_here_alone(play, step):
    async def scenario(stage):
        app = await stage.open()
        await stage.mid_turn()
        hold = stage.hold_step(step)
        await stage.type("/detach")
        await stage.moving(hold)
        quit_now(app)
        await stage.left()
        hold.go()
        await stage.settled()
        # Nothing ran on the way out, and the session is this process's to close.
        assert stage.asked() == {"here": ["hello", "hang on"]}
        assert stage.owner() == "here" and tidies_worktree(app)
        assert f"Continue with: pcode --continue {stage.saved.info.id}" in stage.shown()
        # No host is left behind, on this conversation or a copy of it.
        assert list(stage.processes) == ([] if step == "stop naming" else ["cccc3333"])
        assert all(process.poll() is not None for process in stage.processes.values())
        assert stage.copies() == 1

    play(scenario)


def test_quitting_while_the_host_is_being_spawned_leaves_no_host(play):
    async def scenario(stage):
        app = await stage.open()
        await stage.mid_turn()
        hold = stage.hold_step("spawn")
        await stage.type("/detach")
        await stage.moving(hold)
        quit_now(app)
        await stage.leaves_past(hold)
        await stage.settled()
        assert stage.asked() == {"here": ["hello", "hang on"]}
        assert all(process.poll() is not None for process in stage.processes.values())

    play(scenario)


def test_quitting_as_this_process_lets_go_leaves_the_host_with_everything(play):
    async def scenario(stage):
        app = await stage.open()
        await stage.mid_turn()
        hold = stage.hold_step("let go")
        await stage.type("/detach")
        await stage.moving(hold)
        await stage.type("typed during")
        quit_now(app)
        await stage.left()
        assert "reattach with: pcode --attach cccc3333" in stage.shown()
        await stage.finish_in("cccc3333")
        await stage.has_run("cccc3333", "typed during")
        assert stage.asked() == MOVED
        assert stage.owner() == "cccc3333" and not tidies_worktree(app)

    play(scenario)


def test_quitting_as_the_moved_session_catches_up_stops_its_host_like_any_quit(play):
    """The terminal shows the host by now, so a quit ends it: nothing runs on unseen."""

    async def scenario(stage):
        app = await stage.open()
        await stage.mid_turn()
        hold = stage.hold_step("catch up")
        await stage.type("/detach")
        await stage.moving(hold)
        quit_now(app)
        await stage.left()
        await asyncio.wait_for(stage.gone["cccc3333"].wait(), TIMEOUT)
        assert stopped_its_host(app) and tidies_worktree(app)
        assert stage.owner() is None
        assert stage.asked()["here"] == ["hello", "hang on"]
        assert f"Continue with: pcode --continue {stage.saved.info.id}" in stage.shown()

    play(scenario)


@pytest.mark.parametrize("step", STEPS)
def test_an_app_restart_signal_during_a_move_waits_for_it_then_leaves_the_host_running(play, step):
    async def scenario(stage):
        app = await stage.open()
        await stage.mid_turn()
        hold = stage.hold_step(step)
        await stage.type("/detach")
        await stage.moving(hold)
        await stage.type("typed during")
        app.app_restart.request()
        app.app_restart.request()  # Twice is once.
        hold.go()
        await stage.left()
        assert not stage.hosts["cccc3333"].stopped.is_set()
        await stage.finish_in("cccc3333")
        await stage.has_run("cccc3333", "typed during")
        assert stage.asked() == MOVED and list(stage.hosts) == ["cccc3333"]
        assert stage.owner() == "cccc3333" and not tidies_worktree(app)
        assert "keeps running in the background. Reattach" in stage.shown()

    play(scenario)


def test_detaching_again_while_moving_leaves_the_host_it_moved_into(play):
    async def scenario(stage):
        app = await stage.open()
        await stage.mid_turn()
        hold = stage.hold_step("connect")
        await stage.type("/detach")
        await stage.moving(hold)
        await stage.type("typed during", "/detach")
        hold.go()
        await stage.seen("Moved mid-turn")
        await stage.finish_in("cccc3333")
        await stage.has_run("cccc3333", "typed during")
        await stage.settled()
        assert stage.asked() == MOVED and list(stage.hosts) == ["cccc3333"]
        assert not app.running
        await stage.left()
        assert not tidies_worktree(app) and stage.owner() == "cccc3333"

    play(scenario)


def test_switching_away_while_moving_leaves_the_moved_session_running(play):
    async def scenario(stage):
        await stage.host(B)
        app = await stage.open()
        await stage.mid_turn()
        hold = stage.hold_step("connect")
        await stage.type("/detach")
        await stage.moving(hold)
        await stage.type(f"/attach {B}")
        hold.go()
        await stage.seen("Moved mid-turn")
        await stage.settled()
        assert "leaving it stops its turn" not in stage.shown()
        await stage.seen(f"Switched to session {B}")
        await stage.say("typed for the second")
        await stage.finish_in("cccc3333")
        await stage.has_run("cccc3333", "queued before")
        assert stage.asked() == {
            "here": ["hello", "hang on"],
            "cccc3333": ["hang on", "queued before"],
            B: ["typed for the second"],
        }
        assert shows(app) == B and stage.owner() == "cccc3333"

    play(scenario)


def test_two_moves_asked_for_at_once_make_one_host(play):
    async def scenario(stage):
        app = await stage.open()
        await stage.mid_turn()
        hold = stage.hold_boot()
        first = asyncio.create_task(app.connection.move_to_host())
        await stage.moving(hold)
        second = asyncio.create_task(app.connection.move_to_host())
        hold.go()
        await asyncio.wait_for(asyncio.gather(first, second), TIMEOUT)
        await stage.finish_in("cccc3333")
        await stage.seen("Echo: queued before")
        assert stage.asked()["cccc3333"] == ["hang on", "queued before"]
        assert list(stage.hosts) == ["cccc3333"] and stage.owner() == shows(app) == "cccc3333"

    play(scenario)


def test_ctrl_c_during_a_move_drops_the_queue_everywhere(play):
    async def scenario(stage):
        app = await stage.open()
        await stage.say("hello")
        hold = stage.hold_step("connect")
        await stage.type("/detach")
        await stage.moving(hold)
        await stage.type("typed before")
        app.cancel()
        await stage.type("typed after")
        hold.go()
        await stage.seen("Echo: typed after")
        assert "Cleared 1 queued message(s)." in stage.output.getvalue()
        assert stage.asked() == {"here": ["hello"], "cccc3333": ["typed after"]}

    play(scenario)


def test_ctrl_c_during_a_move_stops_the_turn_too(play):
    async def scenario(stage):
        app = await stage.open()
        await stage.mid_turn()
        hold = stage.hold_step("connect")
        await stage.type("/detach")
        await stage.moving(hold)
        app.cancel()
        hold.go()
        await stage.seen("the background host cccc3333")
        await stage.type("typed after")
        await stage.until(lambda: "cccc3333" in stage.asked())
        assert stage.asked()["cccc3333"][0] == "typed after"

    play(scenario)


def test_ctrl_c_as_this_process_lets_go_stops_the_turn_in_the_host(play):
    async def scenario(stage):
        app = await stage.open()
        await stage.mid_turn()
        hold = stage.hold_step("let go")
        await stage.type("/detach")
        await stage.moving(hold)
        await stage.until(lambda: "hang on" in stage.scripts["cccc3333"].gates)
        app.cancel()
        hold.go()
        await stage.seen("the background host cccc3333")
        await stage.say("typed after")
        assert stage.asked()["cccc3333"] == ["hang on", "typed after"]

    play(scenario)


def test_ctrl_c_during_a_restart_stops_the_turn_the_successor_would_continue(play):
    async def scenario(stage):
        await stage.host(A)
        app = await stage.open(on=A)
        await stage.mid_turn()
        boot = stage.hold_boot()
        await stage.type("/restart")
        await stage.moving(boot)
        await stage.type("typed before")
        app.cancel()
        await stage.type("typed after")
        boot.go()
        await stage.seen("Restarted on the current pcode")
        await stage.seen("Echo: typed after")
        assert stage.asked()[shows(app)][-1] == "typed after"
        for dropped in ("queued before", "typed before"):
            assert dropped not in stage.asked()[shows(app)]

    play(scenario)


def test_a_move_that_fails_to_stop_the_turn_carries_on_here(play):
    async def scenario(stage):
        app = await stage.open()
        await stage.mid_turn()
        stage.fail_once(app.controller.side_questions, "cancel")
        await stage.type("/detach")
        await stage.seen("failed (RuntimeError)")
        await stage.settled()
        assert not held_here(app)
        await stage.finish_in("here")
        await stage.seen("Echo: queued before")
        assert stage.asked() == {"here": ["hello", "hang on", "hang on", "queued before"]}

    play(scenario)


def test_a_session_another_process_took_during_a_failed_move_says_so(play):
    """Shown a warning rather than left to write a conversation someone else owns."""

    async def scenario(stage):
        app = await stage.open()
        await stage.say("hello")
        stage.spawn_error = OSError("no room for a host")
        thief = FileLock(stage.saved.directory / ".lock")

        async def take(identity):
            thief.acquire(timeout=0)

        stage.on_boot = take
        try:
            await stage.type("/detach")
            await stage.seen("so it carries on here: no room for a host")
            assert stage.owner() == "another process" and shows(app) == "here"
            assert "Another process opened this session meanwhile" in stage.shown()
            assert flags(app) == set() and not held_here(app)
        finally:
            thief.release()

    play(scenario)


def test_a_session_another_process_took_before_the_spawn_says_so(play):
    async def scenario(stage):
        await stage.open()
        await stage.say("hello")
        thief = FileLock(stage.saved.directory / ".lock")
        close = stage.saved.close

        def close_and_lose_it():
            close()
            thief.acquire(timeout=0)

        stage.saved.close = close_and_lose_it
        try:
            await stage.type("/detach")
            await stage.seen("lock could not be handed to a host")
            assert stage.owner() == "another process"
            assert "Another process opened this session meanwhile" in stage.shown()
        finally:
            stage.saved.close = close
            thief.release()

    play(scenario)


def test_a_move_whose_replay_fails_still_runs_the_turn_in_the_host_once(play):
    async def scenario(stage):
        app = await stage.open()
        await stage.mid_turn()
        stage.fail_once(app, "replay")  # As over a record this version cannot draw.
        await stage.type("/detach")
        await stage.seen("failed (RuntimeError)")
        await stage.finish_in("cccc3333")
        await stage.has_run("cccc3333", "queued before")
        assert stage.asked() == {
            "here": ["hello", "hang on"],
            "cccc3333": ["hang on", "queued before"],
        }
        assert stage.owner() == shows(app) == "cccc3333"
        assert flags(app) == set() and not tidies_worktree(app)

    play(scenario)


def test_a_move_asked_for_once_idle_that_fails_is_not_retried_and_loses_nothing(play, banners):
    """`/new PROMPT` moves this session once idle: one try, then it stays here."""

    async def scenario(stage):
        app = await stage.open()
        await stage.mid_turn()
        await stage.type("/new look elsewhere")
        await stage.until(lambda: any("keeps running in the background" in b for b in banners))
        assert flags(app) == {"host_when_idle"} and previous_of(app)[0] == "cccc3333"
        stage.spawn_error = OSError("no room for a host")
        stage.script.release("hang on")
        await stage.seen("so it carries on here: no room for a host")
        assert flags(app) == set() and stage.owner() == shows(app) == "here"
        await stage.say("still here")
        assert stage.asked() == {
            "here": ["hello", "hang on", "queued before", "still here"],
            "cccc3333": ["look elsewhere"],
        }

    play(scenario)


# --- Restarting the host shown ---


def test_a_prompt_typed_as_the_host_stops_its_turn_goes_to_the_successor_once(play):
    async def scenario(stage):
        host = await stage.host(A)
        app = await stage.open(on=A)
        await stage.mid_turn()
        hold = stage.hold(host.controller, "settle_for_handoff")
        await stage.type("/restart")
        await stage.moving(hold)
        assert flags(app) == {"moving", "restarting"}
        await stage.type("typed during")
        assert app.connection.typed_ahead  # The old host may have packed up already.
        hold.go()
        await stage.seen("Restarted on the current pcode")
        successor = shows(app)
        await stage.finish_in(successor)
        await stage.seen("Echo: typed during")
        assert stage.asked() == {
            A: ["hello", "hang on"],
            successor: ["hang on", "queued before", "typed during"],
        }
        assert stage.owner() == successor == host.successor and stage.copies() == 1
        assert flags(app) == set() and previous_of(app)[0] != A
        assert "has exited" not in stage.shown()

    play(scenario)


def test_a_prompt_typed_between_a_host_and_its_successor_is_not_lost(play):
    async def scenario(stage):
        await stage.host(A)
        app = await stage.open(on=A)
        await stage.mid_turn()
        boot = stage.hold_boot()
        await stage.type("/restart")
        await stage.moving(boot)
        await stage.type("typed in the gap")
        boot.go()
        await stage.seen("Restarted on the current pcode")
        await stage.finish_in(shows(app))
        await stage.say("typed after")  # Anything sent before it has arrived by now.
        assert len(stage.fate("typed in the gap")) == 1

    play(scenario)


def test_a_prompt_typed_before_a_successor_that_cannot_be_reached_is_named(play):
    async def scenario(stage):
        await stage.host(A)
        app = await stage.open(on=A)
        await stage.mid_turn()
        hold = stage.hold_step("connect")
        hold.error = HostError("no answer yet")
        await stage.type("/restart")
        await stage.moving(hold)
        await stage.until(lambda: app.runtime.lost)
        await stage.type("typed in the gap")
        hold.go()
        await stage.seen("The session host did not restart: no answer yet")
        await stage.settled()
        assert stage.fate("typed in the gap") == ["shown"] and not app.activity.busy

    play(scenario)


def test_a_restart_whose_successor_never_starts_names_what_was_waiting(play):
    async def scenario(stage):
        await stage.host(A)
        app = await stage.open(on=A)
        await stage.mid_turn()
        stage.successors = False
        await stage.type("/restart")
        await stage.seen("could not start its successor")
        assert "its interrupted turn (pcode --continue it, then /continue)" in stage.shown()
        assert "what was queued: queued before" in stage.shown()
        assert f"pcode --continue {stage.saved.info.id} resumes it" in stage.shown()
        assert stage.asked() == {A: ["hello", "hang on"]} and stage.owner() is None
        assert flags(app) == set() and not app.activity.busy
        quit_now(app)
        await stage.left()
        # The host has gone, so there is nothing to stop and no worktree to ask about.
        assert not stopped_its_host(app) and not tidies_worktree(app)

    play(scenario)


def test_a_restart_that_cannot_reach_its_successor_says_how_to_and_that_works(play):
    async def scenario(stage):
        host = await stage.host(A)
        app = await stage.open(on=A)
        await stage.mid_turn()
        hold = stage.hold_step("connect")
        hold.error = HostError("no answer yet")
        await stage.type("/restart")
        await stage.moving(hold)
        hold.go()
        await stage.seen("The session host did not restart: no answer yet")
        successor = host.successor
        assert f"/attach {successor} shows its successor" in stage.shown()
        assert shows(app) == A and flags(app) == set()
        await stage.type(f"/attach {successor}")
        await stage.seen(f"Switched to session {successor}")
        await stage.finish_in(successor)
        await stage.seen("Echo: queued before")
        assert stage.asked()[successor] == ["hang on", "queued before"]
        assert stage.owner() == shows(app) == successor

    play(scenario)


def test_a_prompt_typed_as_a_host_refuses_to_restart_itself_goes_to_its_replacement(play):
    async def scenario(stage):
        from pcode.remote import TOO_OLD_TO_RESTART

        await stage.host(A)
        app = await stage.open(on=A)
        await stage.say("hello")
        asking = stage._hold()

        async def restart_entry(entry, **options):
            await asking.wait()
            return "", TOO_OLD_TO_RESTART

        stage.monkeypatch.setattr("pcode.remote.restart_entry", restart_entry)
        await stage.type("/restart")
        await stage.moving(asking)
        await stage.type("typed during")
        asking.go()
        await stage.seen("Restarted on the current pcode (cccc3333)")
        await stage.seen("Echo: typed during")
        assert stage.asked() == {A: ["hello"], "cccc3333": ["typed during"]}
        assert shows(app) == "cccc3333" and flags(app) == set()

    play(scenario)


def test_quitting_as_a_host_is_replaced_from_here_leaves_nothing_running(play):
    async def scenario(stage):
        from pcode.remote import TOO_OLD_TO_RESTART

        await stage.host(A)
        app = await stage.open(on=A)
        await stage.say("hello")

        async def restart_entry(entry, **options):
            return "", TOO_OLD_TO_RESTART

        stage.monkeypatch.setattr("pcode.remote.restart_entry", restart_entry)
        hold = stage.hold_step("connect")
        await stage.type("/restart")
        await stage.moving(hold)
        quit_now(app)
        await stage.left()
        hold.go()
        await stage.settled()
        assert stage.owner() is None and tidies_worktree(app)
        assert f"Continue with: pcode --continue {stage.saved.info.id}" in stage.shown()

    play(scenario)


def test_quitting_after_ctrl_c_in_a_restart_says_the_turn_may_go_on(play):
    async def scenario(stage):
        await stage.host(A)
        app = await stage.open(on=A)
        await stage.mid_turn()
        boot = stage.hold_boot()
        await stage.type("/restart")
        await stage.moving(boot)
        await stage.until(lambda: app.runtime.lost)
        app.cancel()
        quit_now(app)
        await stage.left()
        assert "The turn stops once the new session host is up" in stage.shown()
        assert "It may continue the turn you cancelled" in stage.shown()

    play(scenario)


def test_quitting_between_a_host_and_its_successor_leaves_the_turn_to_the_successor(play):
    async def scenario(stage):
        host = await stage.host(A)
        app = await stage.open(on=A)
        await stage.mid_turn()
        boot = stage.hold_boot()
        await stage.type("/restart")
        await stage.moving(boot)
        await stage.until(lambda: app.runtime.lost)
        await stage.type("typed in the gap")
        quit_now(app)
        await stage.left()
        # The worktree is the successor's: this terminal must not ask to remove it.
        assert not tidies_worktree(app)
        assert f"Reattach: pcode --attach {host.successor}" in stage.shown()
        assert "Not sent, as this terminal is exiting: typed in the gap" in stage.shown()
        boot.go()
        await stage.until(lambda: host.successor in stage.hosts)
        await stage.finish_in(host.successor)
        await stage.has_run(host.successor, "queued before")
        assert stage.asked()[host.successor] == ["hang on", "queued before"]
        assert stage.owner() == host.successor

    play(scenario)


def test_quitting_as_a_host_begins_its_restart_does_not_call_the_session_stopped(play):
    async def scenario(stage):
        host = await stage.host(A)
        app = await stage.open(on=A)
        await stage.mid_turn()
        hold = stage.hold(host.controller, "settle_for_handoff")
        await stage.type("/restart")
        await stage.moving(hold)
        quit_now(app)
        await stage.left()
        hold.go()
        await asyncio.wait_for(stage.gone[A].wait(), TIMEOUT)
        await stage.settled()
        # The successor runs on: the terminal says so, and leaves it its worktree.
        assert not stage.hosts[host.successor].stopped.is_set()
        assert not tidies_worktree(app)
        assert "Stopped the session host" not in stage.shown()
        assert f"Reattach: pcode --continue {stage.saved.info.id}" in stage.shown()

    play(scenario)


def test_restarting_twice_at_once_restarts_each_host_once(play):
    async def scenario(stage):
        host = await stage.host(A)
        app = await stage.open(on=A)
        await stage.mid_turn()
        boot = stage.hold_boot()
        await stage.type("/restart")
        await stage.moving(boot)
        second = asyncio.create_task(app.session_hosts.restart_host())
        boot.go()
        await asyncio.wait_for(second, TIMEOUT)
        last = shows(app)
        assert list(stage.hosts) == [A, host.successor, last]
        await stage.finish_in(last)
        await stage.seen("Echo: queued before")
        assert stage.asked()[last] == ["hang on", "queued before"]
        assert "queued before" not in stage.asked().get(host.successor, [])
        assert stage.owner() == last and flags(app) == set() and stage.copies() == 1

    play(scenario)


def test_an_app_restart_signal_during_a_restart_waits_and_leaves_the_successor_running(play):
    async def scenario(stage):
        host = await stage.host(A)
        app = await stage.open(on=A)
        await stage.mid_turn()
        boot = stage.hold_boot()
        await stage.type("/restart")
        await stage.moving(boot)
        app.app_restart.request()
        boot.go()
        await stage.left()
        successor = host.successor
        assert list(stage.hosts) == [A, successor]
        assert not stage.hosts[successor].stopped.is_set() and not tidies_worktree(app)
        assert f"Reattach: pcode --attach {successor}" in stage.shown()
        await stage.finish_in(successor)
        await stage.has_run(successor, "queued before")
        assert stage.asked()[successor] == ["hang on", "queued before"]

    play(scenario)


def test_an_app_restart_signal_on_an_older_host_restarts_it_and_leaves_the_turn_there(play):
    async def scenario(stage):
        host = await stage.host(A)
        app = await stage.open(on=A)
        await stage.mid_turn()
        stage.monkeypatch.setattr("pcode.host_protocol.code_fingerprint", lambda: "newer")
        app.app_restart.request()
        await stage.left()
        successor = host.successor
        await stage.finish_in(successor)
        await stage.has_run(successor, "queued before")
        assert stage.asked() == {
            A: ["hello", "hang on"],
            successor: ["hang on", "queued before"],
        }
        assert list(stage.hosts) == [A, successor] and stage.owner() == successor
        assert flags(app) == {"detach_requested"}
        assert f"Reattach: pcode --attach {successor}" in stage.shown()

    play(scenario)


def test_a_host_too_old_to_restart_itself_that_cannot_be_replaced_leaves_nothing_running(play):
    async def scenario(stage):
        from pcode.remote import TOO_OLD_TO_RESTART

        await stage.host(A)
        app = await stage.open(on=A)
        await stage.say("hello")

        async def restart_entry(entry, **options):
            return "", TOO_OLD_TO_RESTART

        stage.monkeypatch.setattr("pcode.remote.restart_entry", restart_entry)
        stage.spawn_error = OSError("no room for a host")
        await stage.type("/restart")
        await stage.seen("/restart failed (OSError)")
        assert stage.hosts[A].stopped.is_set() and stage.hosts[A].keep_worktree
        assert stage.owner() is None and stage.copies() == 1
        assert flags(app) == set() and not tidies_worktree(app)
        # Tried again once there is room, the same conversation comes back.
        stage.spawn_error = None
        await stage.type("/restart")
        await stage.seen("Restarted on the current pcode (cccc3333)")
        await stage.say("back again")
        assert stage.owner() == shows(app) == "cccc3333" and stage.copies() == 1

    play(scenario)


# --- Showing another session ---


def test_a_prompt_sent_just_before_switching_runs_in_the_host_it_was_typed_for(play):
    async def scenario(stage):
        await stage.host(A)
        await stage.host(B)
        app = await stage.open(on=A)
        await stage.say("hello")
        await stage.type("last words", f"/attach {B}")
        await stage.seen(f"Switched to session {B}")
        await stage.say("first words")
        await stage.has_run(A, "last words")
        assert stage.asked() == {A: ["hello", "last words"], B: ["first words"]}
        assert previous_of(app) == (A, stage.saved.info.id) and stage.owner() == A

    play(scenario)


def test_a_prompt_sent_just_before_detaching_runs_in_the_host(play):
    async def scenario(stage):
        host = await stage.host(A)
        app = await stage.open(on=A)
        await stage.say("hello")
        await stage.type("last words", "/detach")
        await stage.left()
        await stage.has_run(A, "last words")
        assert stage.asked() == {A: ["hello", "last words"]} and stage.owner() == A
        assert not host.stopped.is_set() and not tidies_worktree(app)
        assert flags(app) == {"detach_requested"}

    play(scenario)


def test_switching_to_a_host_that_refuses_stays_on_this_one(play):
    async def scenario(stage):
        await stage.host(A)
        await stage.host(B)
        app = await stage.open(on=A)
        await stage.say("hello")
        hold = stage.hold_step("connect")
        hold.error = HostError("the host is busy booting")
        await stage.type(f"/attach {B}")
        await stage.moving(hold)
        await stage.type("typed during")
        hold.go()
        await stage.seen("the host is busy booting")
        await stage.seen("Echo: typed during")
        assert stage.asked() == {A: ["hello", "typed during"]}
        assert shows(app) == A and flags(app) == set() and previous_of(app) == (None, None)

    play(scenario)


def test_a_host_that_goes_while_switching_away_from_it_is_not_offered_to_go_back_to(play):
    async def scenario(stage):
        host = await stage.host(A)
        await stage.host(B)
        app = await stage.open(on=A)
        await stage.say("hello")
        hold = stage.hold_step("connect")
        await stage.type(f"/attach {B}")
        await stage.moving(hold)
        host.stop()
        await stage.seen(f"The session host {A} has exited")
        hold.go()
        await stage.seen(f"Switched to session {B}")
        await stage.say("still working")
        assert shows(app) == B and previous_of(app) == (None, None) and flags(app) == set()
        assert stage.shown().count("has exited") == 1

    play(scenario)


def test_leaving_a_session_that_runs_here_says_what_it_drops_and_never_sends_it_on(play):
    async def scenario(stage):
        await stage.host(B)
        app = await stage.open()
        await stage.say("hello")
        hold = stage.hold_step("let go")
        await stage.type(f"/attach {B}")
        await stage.moving(hold)
        await stage.type("typed for the first")
        hold.go()
        await stage.seen(f"Switched to session {B}")
        await stage.say("typed for the second")
        assert stage.asked() == {"here": ["hello"], B: ["typed for the second"]}
        assert "Cleared 1 queued message(s)." in stage.output.getvalue()
        # Let go of, and named as what `/attach -` resumes.
        assert stage.owner() is None and previous_of(app) == (None, stage.saved.info.id)
        assert not flags(app) and not tidies_worktree(app)

    play(scenario)


def test_quitting_while_leaving_a_session_that_runs_here_keeps_it_this_process_s(play):
    async def scenario(stage):
        other = await stage.host(B)
        app = await stage.open()
        await stage.say("hello")
        hold = stage.hold_step("let go")
        await stage.type(f"/attach {B}")
        await stage.moving(hold)
        quit_now(app)
        await stage.left()
        assert stage.owner() == shows(app) == "here" and tidies_worktree(app)
        assert f"Continue with: pcode --continue {stage.saved.info.id}" in stage.shown()
        assert not other.stopped.is_set() and stage.asked() == {"here": ["hello"]}

    play(scenario)


# Latent: nothing `leave_controller` awaits is known to raise today.
def test_a_switch_that_fails_to_leave_this_session_keeps_it_working(play):
    async def scenario(stage):
        await stage.host(B)
        app = await stage.open()
        await stage.say("hello")

        failing = RuntimeError("could not save the side answers")
        side = app.controller.side_questions
        stage.hold(side, "records_settled", error=failing).go()
        await stage.type(f"/attach {B}")
        await stage.seen("failed (RuntimeError)")
        assert previous_of(app) == (None, None)
        await stage.type("typed after", "/help")
        await stage.seen("Echo: typed after")
        await stage.settled()
        assert len(stage.fate("typed after")) == 1
        # Tried again it goes through: nothing of the failed try is left behind.
        await stage.idle()
        await stage.type(f"/attach {B}")
        await stage.seen(f"Switched to session {B}")

    play(scenario)


@pytest.mark.parametrize("command", [f"/attach {B}", "/detach"])
def test_a_host_that_goes_before_it_is_shown_is_said_to_have_gone(play, command):
    async def scenario(stage):
        await stage.host(B)
        app = await stage.open()
        await stage.say("hello")
        hold = stage.hold_step("let go")
        await stage.type(command)
        await stage.moving(hold)
        target = B if command != "/detach" else "cccc3333"
        stage.hosts[target].stop()
        await asyncio.wait_for(stage.gone[target].wait(), TIMEOUT)
        await stage.settled()
        await stage.type("typed too late")
        hold.go()
        await stage.until(lambda: shows(app) == target)
        await stage.settled()
        assert stage.shown().count("has exited") == 1
        if command == "/detach":  # Else the session left said what it dropped.
            assert stage.fate("typed too late") == ["shown"] and not app.activity.busy

    play(scenario)


def test_a_switch_whose_replay_fails_still_shows_what_the_host_does_next(play):
    async def scenario(stage):
        await stage.host(A)
        other = await stage.host(B)
        app = await stage.open(on=B)
        await stage.say("hello")
        await stage.type(f"/attach {A}")
        await stage.seen(f"Switched to session {A}")
        stage.fail_once(app, "replay")  # As over a record this version cannot draw.
        await stage.type(f"/attach {B}")
        await stage.seen("failed (RuntimeError)")
        await stage.type("typed after")
        await stage.until(lambda: asked(stage.scripts[B]) == ["hello", "typed after"])
        await stage.until(lambda: not other.busy)
        await stage.settled()
        assert "Echo: typed after" in stage.shown()

    play(scenario)


def test_an_app_restart_signal_while_switching_from_a_session_here_loses_neither(play):
    """The signal wins: the session here moves into a host, and the switch is called off."""

    async def scenario(stage):
        other = await stage.host(B)
        app = await stage.open()
        await stage.say("hello")
        hold = stage.hold_step("let go")
        await stage.type(f"/attach {B}")
        await stage.moving(hold)
        await stage.type("typed during")
        app.app_restart.request()
        await stage.left()
        await stage.has_run("cccc3333", "typed during")
        assert stage.asked() == {"here": ["hello"], "cccc3333": ["typed during"]}
        assert stage.owner() == shows(app) == "cccc3333" and not tidies_worktree(app)
        assert not other.stopped.is_set() and stage.copies() == 1

    play(scenario)


def test_a_switch_that_finishes_under_an_app_restart_move_does_not_break_it(play):
    async def scenario(stage):
        await stage.host(B)
        app = await stage.open()
        await stage.say("hello")
        leaving = stage.hold_step("let go")
        await stage.type(f"/attach {B}")
        await stage.moving(leaving)
        connecting = stage.hold_step("connect")
        app.app_restart.request()
        await stage.moving(connecting)
        leaving.go()
        await stage.settled()
        connecting.go()
        await stage.left()
        assert "Moving for the restart failed" not in stage.shown()
        assert stage.owner() == "cccc3333" and stage.copies() == 1

    play(scenario)


# --- Starting a host beside this session ---


@pytest.mark.parametrize("fail", [fail_to_spawn, die_before_the_welcome])
def test_a_background_session_that_never_starts_leaves_this_one_running(play, fail):
    async def scenario(stage):
        app = await stage.open()
        await stage.mid_turn()
        why = fail(stage)
        await stage.type("/new look elsewhere")
        await stage.seen(why if fail is not fail_to_spawn else "failed (OSError)")
        assert flags(app) == set() and previous_of(app) == (None, None)
        stage.script.release("hang on")
        await stage.seen("Echo: queued before")
        assert stage.asked() == {"here": ["hello", "hang on", "queued before"]}
        assert stage.owner() == "here"

    play(scenario)


def test_the_prompt_for_a_background_session_that_never_starts_is_not_lost(play):
    async def scenario(stage):
        await stage.open()
        await stage.say("hello")
        why = die_before_the_welcome(stage)
        await stage.type("/new look elsewhere")
        await stage.seen(why)
        await stage.settled()
        assert stage.fate("look elsewhere") == ["shown"]

    play(scenario)


@pytest.mark.parametrize("how", ["quit", "app restart"])
def test_leaving_while_a_background_session_starts_does_not_lose_its_prompt(play, how):
    async def scenario(stage):
        app = await stage.open()
        await stage.say("hello")
        hold = stage.hold_step("connect")
        await stage.type("/new look elsewhere")
        await stage.moving(hold)
        if how == "quit":
            quit_now(app)
        else:
            app.app_restart.request()
        await stage.leaves_past(hold)
        if how == "app restart":  # Its host has the prompt, and asks its model in its own time.
            await stage.until(lambda: stage.fate("look elsewhere"))
        await stage.settled()
        assert len(stage.fate("look elsewhere")) == 1
        # Left running only with the prompt it was started for.
        assert stage.hosts["cccc3333"].stopped.is_set() == (how == "quit")

    play(scenario)


def test_a_prompt_typed_while_a_new_session_starts_stays_with_the_one_shown(play):
    async def scenario(stage):
        await stage.host(A)
        app = await stage.open(on=A)
        await stage.say("hello")
        hold = stage.hold_boot()
        starting = asyncio.create_task(app.session_hosts.start_host_session())
        await stage.moving(hold)
        await stage.type("typed during")
        await stage.seen("Echo: typed during")
        hold.go()
        await asyncio.wait_for(starting, TIMEOUT)
        await stage.say("a fresh start")
        assert stage.asked() == {A: ["hello", "typed during"], "cccc3333": ["a fresh start"]}
        assert shows(app) == "cccc3333" and previous_of(app) == (A, stage.saved.info.id)

    play(scenario)


# --- Before the first host answers ---


def test_what_is_typed_before_a_resumed_host_answers_reaches_its_replacement_once(play):
    """`--continue` found a host that stops before this terminal gets there."""

    async def scenario(stage):
        saved = await stage.finished_session()
        hold = stage.hold_boot()
        app = await stage.open(on=HostLaunch("dead0000", resume=saved.info.id))
        await stage.moving(hold)
        await stage.type("typed first", "typed second")
        hold.go()
        await stage.seen("Echo: typed second")
        assert stage.asked() == {"cccc3333": ["typed first", "typed second"]}
        assert stage.owner() == shows(app) == "cccc3333" and stage.copies() == 1

    play(scenario)


def test_an_app_restart_signal_before_the_host_answers_still_delivers_what_was_typed(play):
    async def scenario(stage):
        host = await stage.host(A)
        hold = stage.hold_step("connect")
        app = await stage.open(on=A)
        await stage.moving(hold)
        await stage.type("typed early")
        app.app_restart.request()
        hold.go()
        await stage.left()
        await stage.until(lambda: stage.asked() == {A: ["typed early"]})
        assert not host.stopped.is_set() and not tidies_worktree(app)

    play(scenario)


def test_quitting_before_a_background_session_gets_its_turn_names_its_prompt(play):
    async def scenario(stage):
        await stage.host(A)
        hold = stage.hold_step("connect")
        app = await stage.open(on=A)
        await stage.moving(hold)
        await stage.type("/new look elsewhere")
        await stage.settled()
        quit_now(app)
        await stage.left()
        assert "Not sent, as this terminal is exiting: look elsewhere" in stage.shown()

    play(scenario)


def test_attaching_elsewhere_before_the_first_host_answers_waits_for_it(play):
    """What was typed first is the first host's, not whichever is shown soonest."""

    async def scenario(stage):
        await stage.host(A)
        await stage.host(B)
        hold = stage.hold_step("connect")
        app = await stage.open(on=A)
        await stage.moving(hold)
        await stage.type("typed early", f"/attach {B}")
        await stage.settled()
        hold.go()
        await stage.seen(f"Switched to session {B}")
        await stage.has_run(A, "typed early")
        assert shows(app) == B and stage.asked() == {A: ["typed early"]}

    play(scenario)


def test_what_is_typed_before_a_host_that_never_answers_is_not_lost(play):
    async def scenario(stage):
        hold = stage.hold_step("connect")
        hold.error = HostError("it never answered")
        app = await stage.open(on=A)
        await stage.moving(hold)
        await stage.type("typed early")
        hold.go()
        await stage.seen("it never answered")
        await stage.settled()
        assert len(stage.fate("typed early")) == 1 or "queued message" in stage.shown()
        # Nor is anything sent since, and another session can still be shown.
        await stage.type("typed after")
        await stage.settled()
        assert stage.fate("typed after") == ["shown"] and not app.activity.busy
        await stage.host(B)
        await stage.type(f"/attach {B}")
        await stage.seen(f"Switched to session {B}")
        await stage.say("typed for the second")
        assert stage.asked() == {B: ["typed for the second"]}

    play(scenario)


# --- The host goes away ---


def test_a_prompt_typed_after_the_host_has_gone_is_not_lost(play):
    async def scenario(stage):
        host = await stage.host(A)
        app = await stage.open(on=A)
        await stage.say("hello")
        host.stop()
        await stage.seen(f"The session host {A} has exited")
        assert flags(app) == set() and not app.activity.busy
        await stage.type("typed after")
        await stage.settled()
        assert stage.fate("typed after") == ["shown"] and not app.activity.busy

    play(scenario)


# --- A session on another machine (`pcode env attach`) ---


class Link:
    """The way to host A "on another machine": a channel that drops, and is asked for again."""

    def __init__(self, monkeypatch) -> None:
        monkeypatch.setattr("pcode.session_connection.RECONNECT_DELAYS", (0.0,))
        self.writer = None
        self.tries: list[str] = []
        self.offline = asyncio.Event()  # Set: the machine cannot be reached.
        self.gone = ""  # Why it will not come back.

    def launch(self) -> HostLaunch:
        return HostLaunch(
            A,
            opener=self._open,
            where="in dev",
            reopen=self._reopen,
            come_back=lambda session: f"pcode env attach dev -c {session}",
        )

    async def _open(self):
        reader, self.writer = await asyncio.open_unix_connection(
            str(socket_path(A)), limit=LINE_LIMIT
        )
        return reader, self.writer

    async def _reopen(self, session: str) -> HostLaunch:
        self.tries.append(session)
        if self.gone:
            raise SessionUnreachable(self.gone)
        if self.offline.is_set():
            raise HostError("ssh: no route to host")
        return self.launch()

    def drop(self, *, offline: bool = False) -> None:
        if offline:
            self.offline.set()
        self.writer.close()


def test_a_dropped_link_is_made_again_and_what_was_typed_meanwhile_arrives_once(play):
    async def scenario(stage):
        host = await stage.host(A)
        link = Link(stage.monkeypatch)
        app = await stage.open(on=link.launch())
        await stage.say("hello")
        link.drop(offline=True)
        await stage.seen("Lost the connection to the session in dev")
        await stage.until(lambda: len(link.tries) > 2)  # It keeps trying.
        assert flags(app) == {"reconnecting"}
        await stage.type("typed offline")
        link.offline.clear()
        await stage.seen("Reconnected to the session in dev")
        await stage.seen("Echo: typed offline")
        assert stage.asked() == {A: ["hello", "typed offline"]}
        assert set(link.tries) == {host.entry.session_id}
        assert flags(app) == set() and "has exited" not in stage.shown()

    play(scenario)


def test_a_session_whose_machine_stopped_says_how_to_come_back(play):
    async def scenario(stage):
        host = await stage.host(A)
        link = Link(stage.monkeypatch)
        app = await stage.open(on=link.launch())
        await stage.say("hello")
        link.gone = "dev is stopped."
        link.drop()
        session = host.entry.session_id
        await stage.seen(f"Come back to it with: pcode env attach dev -c {session}")
        assert "dev is stopped" in stage.shown()
        await stage.type("typed after")
        await stage.settled()
        assert stage.fate("typed after") == ["shown"] and not app.activity.busy
        assert len(link.tries) == 1

    play(scenario)


def test_what_was_typed_for_a_lost_session_is_not_sent_to_the_one_shown_instead(play):
    async def scenario(stage):
        await stage.host(A)
        await stage.host(B)
        link = Link(stage.monkeypatch)
        app = await stage.open(on=link.launch())
        await stage.say("hello")
        link.drop(offline=True)
        await stage.seen("Lost the connection")
        await stage.type("meant for dev", f"/attach {B}")
        await stage.seen(f"Switched to session {B}")
        await stage.say("meant for b")
        tries = len(link.tries)
        await stage.settled()
        assert stage.asked() == {A: ["hello"], B: ["meant for b"]}
        assert stage.fate("meant for dev") == ["shown"]
        assert shows(app) == B and len(link.tries) <= tries + 1

    play(scenario)


def test_quitting_while_reconnecting_leaves_the_session_running_there(play):
    async def scenario(stage):
        host = await stage.host(A)
        link = Link(stage.monkeypatch)
        app = await stage.open(on=link.launch())
        await stage.say("hello")
        link.drop(offline=True)
        await stage.seen("Lost the connection")
        quit_now(app)
        await stage.left()
        assert not host.stopped.is_set() and not tidies_worktree(app)
        assert f"pcode env attach dev -c {host.entry.session_id}" in stage.shown()

    play(scenario)


def test_restart_and_fork_are_refused_for_a_session_on_another_machine(play):
    async def scenario(stage):
        host = await stage.host(A)
        link = Link(stage.monkeypatch)
        await stage.open(on=link.launch())
        await stage.say("hello")
        await stage.type("/restart")
        await stage.seen("/restart is not supported there yet")
        await stage.type("/fork try it")
        await stage.seen("/fork is not supported there yet")
        await stage.say("still here")
        assert not host.stopped.is_set() and set(stage.hosts) == {A}

    play(scenario)


def test_what_was_sent_into_a_dead_link_is_named_not_lost_or_sent_twice(play):
    async def scenario(stage):
        host = await stage.host(A)
        link = Link(stage.monkeypatch)
        app = await stage.open(on=link.launch())
        await stage.say("hello")
        await stage.until(lambda: not app.controller.unconfirmed)  # The host has that one.
        # The link is dead and nothing says so yet: what is written to it goes nowhere.
        stage.monkeypatch.setattr(link.writer, "write", lambda data: None)
        await stage.type("into the void")
        await stage.settled()
        link.drop()
        await stage.seen("These may not have arrived")
        await stage.seen("Reconnected to the session in dev")
        await stage.say("after")
        assert stage.asked() == {A: ["hello", "after"]}
        said = stage.shown().split("These may not have arrived")[1]
        assert "into the void" in said and "hello" not in said.split("Reconnected")[0]
        assert not host.stopped.is_set()

    play(scenario)


def test_why_reconnecting_fails_is_said_once_and_stop_does_not_claim_to_have_stopped_it(play):
    async def scenario(stage):
        host = await stage.host(A)
        link = Link(stage.monkeypatch)
        await stage.open(on=link.launch())
        await stage.say("hello")
        link.drop(offline=True)
        await stage.until(lambda: len(link.tries) > 3)
        await stage.seen("Still reconnecting: ssh: no route to host")
        assert stage.shown().count("no route to host") == 1
        await stage.type("/stop")
        await stage.left()
        assert "could not be told to stop" in stage.shown()
        assert "Stopped the session" not in stage.shown() and not host.stopped.is_set()

    play(scenario)


def test_another_session_can_be_shown_while_a_lost_one_is_slow_to_answer(play):
    async def scenario(stage):
        await stage.host(A)
        await stage.host(B)
        link = Link(stage.monkeypatch)
        app = await stage.open(on=link.launch())
        await stage.say("hello")
        hold = stage.hold(link, "_open")
        link.drop()
        await hold.reached.wait()
        await stage.type(f"/attach {B}")
        await stage.seen(f"Switched to session {B}")
        hold.go()
        await stage.settled()
        await stage.say("meant for b")
        assert shows(app) == B and stage.asked() == {A: ["hello"], B: ["meant for b"]}

    play(scenario)
