"""What becomes of a message: sent once, in order, or said to be dropped; and what Ctrl+C stops.

The promises, whatever the session is doing when a message arrives:

- every message reaches the model exactly once, or the user is told it was dropped,
- messages keep the order they were sent in, within what their send mode means,
- Ctrl+C stops what is running and drops what waits, and what is sent next still runs,
- the session never reads as busy with nothing running, nor idle while something is.

Each test drives a bare `SessionController` through a `Stage`: a scripted runtime that
stops at named points of a turn (`hold`) until the test lets it go on. Nothing here
sleeps to win a race. `Stage.close` checks the last promise after every test.

What the tests read of the controller's private state is behind the helpers below, so
moving that state elsewhere means editing them, not the tests.
"""

import asyncio
import json
import shlex
import sys
import threading
from contextlib import asynccontextmanager
from types import SimpleNamespace

import pytest
from pydantic_ai.exceptions import ModelHTTPError

from pcode.commands import Command
from pcode.controller import SessionController
from pcode.jobs import JobRegistry
from pcode.mcp_status import server_statuses
from pcode.queue_holds import HoldKind
from pcode.runtime import Message, TextDelta, ToolStarted, ToolSummary
from pcode.ui import Activity

TIMEOUT = 10.0  # Only a failing test waits this long.
MODES = ("steering", "queue", "interrupt")
CONTINUE = "(continue)"  # What a turn that asks again from the checkpoint is sent.
PROVIDER_WAKE = "(provider wake)"  # And one that only drains the provider's own updates.
CLEARED = "Cleared {} queued message(s)."


# --- The controller's private state ---


def start_loops(controller) -> list[asyncio.Task]:
    """The two loops that take messages and commands, as the terminal and a host run them."""
    return [
        asyncio.create_task(controller.consume()),
        asyncio.create_task(controller.consume_commands()),
    ]


def open_for_messages(controller) -> None:
    """The agent is built, before anything was sent."""
    controller.open_queue()


def running_tasks(controller) -> list[asyncio.Task]:
    """The turn, compaction, MCP work and sign-in under way."""
    return controller.tasks()


def finish_startup(controller, error: Exception | None = None) -> None:
    """The agent is built, or failed to be: what `PreviewApp._initialize` does then."""
    if error is not None:
        controller.startup_error = error
        controller.view.error(str(error), title="Agent startup failed")
        controller.clear_queue()
        controller.activity.busy = False
    controller.open_queue()


def at_rest(controller) -> bool:
    """Nothing runs, nothing waits, and nothing holds back what is sent next."""
    return (
        not controller.working()
        and controller.turns.current is None
        and not controller.holds.held(HoldKind.COMMAND, HoldKind.MCP, HoldKind.HISTORY)
        and not controller.queue.waiting_commands
        and not controller.activity.queued_prompts
    )


def stop_session(controller) -> None:
    """The session ends, as `/quit` and a stopping host end it."""
    controller.running = False
    controller.cancel_all()


def reload_before_next_message(controller, reload) -> None:
    """An extension asked for a reload while something other than a turn was running."""

    async def reload_extensions():
        controller.reload_pending = False
        await reload()

    controller.reload_extensions = reload_extensions
    controller.reload_pending = True


@asynccontextmanager
async def side_thread_merge(controller, merging):
    """A `/btw` thread being merged into the conversation, stopped at `merging`."""
    side = controller.side_questions
    side.check_bridge = lambda *_args: None
    side._merge = lambda _follows: merging.wait()
    merge = asyncio.create_task(side.keep_thread("thread", "merge"))
    yield
    await merge


async def poll_jobs(controller) -> None:
    """One look at the shell jobs, which may start a turn for one that finished."""
    watch = asyncio.create_task(controller.watch_jobs())
    await asyncio.sleep(0)
    watch.cancel()
    await asyncio.gather(watch, return_exceptions=True)


# --- The stage ---


class Hold:
    """A point the work stops at, once, until `go`."""

    def __init__(self) -> None:
        self.reached = asyncio.Event()
        self.released = asyncio.Event()

    def go(self) -> None:
        self.released.set()

    async def wait(self) -> None:
        self.reached.set()
        await self.released.wait()

    async def __aenter__(self) -> "Hold":
        async with asyncio.timeout(TIMEOUT):
            await self.reached.wait()
        return self

    async def __aexit__(self, *_error) -> None:
        self.go()


class View:
    """Keeps what the session showed, in order; it paints nothing."""

    def __init__(self) -> None:
        self.calls: list[tuple[str, tuple]] = []

    def __getattr__(self, name: str):
        if name.startswith("_"):
            raise AttributeError(name)
        return lambda *args, **kwargs: self.calls.append((name, args))

    async def after_turn(self) -> None:
        self.calls.append(("after_turn", ()))

    async def after_command(self, tag=None) -> None:
        self.calls.append(("after_command", (tag,)))

    def shown(self, *names: str) -> list[str]:
        return [str(args[0]) if args else name for name, args in self.calls if name in names]


class Owner:
    """A headless sender: told once that its message started, or that it never will."""

    def __init__(self) -> None:
        self.heard: list[str] = []

    def started(self) -> None:
        self.heard.append("started")

    def dropped(self) -> None:
        self.heard.append("dropped")


class Servers:
    """The runtime's MCP side: enabling a server waits at a hold, or fails."""

    def __init__(self, runtime: "Runtime") -> None:
        self.runtime = runtime
        self.enabled: dict[str, object] = {}
        self.error: Exception | None = None
        self.statuses = server_statuses()

    def disable(self, name: str) -> None:
        self.enabled.pop(name, None)

    async def enable(self, name: str, **_options) -> None:
        await self.runtime.work(f"enabling {name}")
        if self.error is not None:
            raise self.error
        self.enabled[name] = object()


class Runtime:
    """A model that makes two requests a turn with a tool between, and says what it was asked.

    `starting`, `streaming`, `tool`, `answering`, `finishing`: the points of a turn, in
    order. `failing` and `stopping` come as an error or a cancellation unwinds it.
    """

    session = None
    recovery_blocked = ""

    def __init__(self, stage: "Stage") -> None:
        self.stage = stage
        self.jobs = JobRegistry()
        self.mcp = Servers(self)
        # New user messages in each request, and the prompt each turn started with.
        self.requests: list[list[str]] = []
        self.turns: list[str] = []
        self.stopped: list[str] = []
        self.errors: dict[str, Exception] = {}
        self.wakes = 0
        self.live = 0
        self.compacting = False

    @property
    def said(self) -> list[str]:
        """Every message the model was sent, in order."""
        return [text for request in self.requests for text in request]

    async def work(self, point: str) -> None:
        """Reach `point`, stopping there if the test holds it. Whatever runs is busy."""
        self.stage.check_busy(point)
        if (hold := self.stage.holds.pop(point, None)) is not None:
            await hold.wait()
            self.stage.check_busy(point)

    def ask(self, *texts: str) -> None:
        self.requests.append([*texts, *map(str, self.take_steering())])

    def settle(self) -> None:
        """The turn's request is over, however it ended."""

    async def stream(self, text, *, provider_continuation=False, **_options):
        text = PROVIDER_WAKE if provider_continuation else CONTINUE if text is None else text
        if provider_continuation:
            self.wakes = 0
        self.live += 1
        self.turns.append(text)
        if self.live > 1 or self.compacting:
            self.stage.broken.append(f"{text!r} started beside other work")
        try:
            await self.work(f"starting {text}")
            self.ask(text)
            yield TextDelta("Looking. ")
            await self.work(f"streaming {text}")
            yield ToolStarted("shell", "ls", "c1", command="ls")
            await self.work(f"tool {text}")
            yield ToolSummary("shell", "ls", call_id="c1", command="ls")
            self.ask()
            await self.work(f"answering {text}")
            if (error := self.errors.pop(text, None)) is not None:
                raise error
            yield Message("Done.")
            await self.work(f"finishing {text}")
        except asyncio.CancelledError:
            self.stopped.append(text)
            await self.work(f"stopping {text}")
            raise
        except Exception:
            await self.work(f"failing {text}")
            raise
        finally:
            self.settle()
            self.live -= 1

    def resend_prompt(self) -> str:
        return self.turns[-1]

    def has_provider_wake(self) -> bool:
        return self.wakes > 0

    async def compact(self, _focus: str):
        self.compacting = True
        try:
            await self.work("compacting")
        except asyncio.CancelledError:
            await self.work("stopping compaction")
            raise
        finally:
            self.compacting = False
        return self

    def description(self) -> str:
        """Of its own compaction's result."""
        return "Compacted."


class SteeredMidStep(Runtime):
    """A provider that is told a message mid-step and shows it once the step ends.

    It calls `take_steering(defer_commit=True)` as the message arrives,
    `commit_steering` at the next boundary, or as the stream closes early.
    """

    taken: list = []

    async def work(self, point: str) -> None:
        await super().work(point)
        if point.startswith("streaming"):
            self.taken = self.take_steering(defer_commit=True)
            if self.taken:
                self.requests.append(list(map(str, self.taken)))
            await super().work(point.replace("streaming", "steered"))

    def ask(self, *texts: str) -> None:
        self.settle()
        super().ask(*texts)

    def settle(self) -> None:
        taken, self.taken = self.taken, []
        self.commit_steering(taken)


class Stage:
    """A session over a scripted runtime, and what a scenario does to it."""

    def __init__(self, runtime=Runtime) -> None:
        self.holds: dict[str, Hold] = {}
        self.view = View()
        self.activity = Activity()
        self.model = runtime(self)
        self.controller = SessionController(self.view, self.activity, self.model)
        self.controller.session_model.start_on("test:local")
        self.controller.interactive = True
        self.controller.closing = lambda: not self.controller.running
        self.broken: list[str] = []  # Promises seen broken as the session ran.
        self.loops: list[asyncio.Task] = []

    # Acting

    def hold(self, point: str) -> Hold:
        hold = self.holds[point] = Hold()
        return hold

    def send(self, text: str, mode: str = "queue", owner: Owner | None = None) -> None:
        self.controller.submit(text, mode, owner=owner)

    def command(self, text: str) -> None:
        self.controller.command(text)

    def ctrl_c(self) -> None:
        self.controller.cancel()

    def handle(self, name: str, handler) -> None:
        """Add a slash command of the test's own."""
        self.controller.registry.register(Command(name, "For the test.", handler))

    # Watching

    def check_busy(self, point: str) -> None:
        if not self.activity.busy:
            self.broken.append(f"idle at {point!r}")

    def check_loops(self) -> None:
        """Neither loop has died, which would leave every later message waiting."""
        for loop in self.loops:
            if loop.done() and self.controller.running:
                error = None if loop.cancelled() else loop.exception()
                raise AssertionError(f"a loop died: {error!r}; said {self.said}")

    async def until(self, predicate, what: str = "") -> None:
        try:
            async with asyncio.timeout(TIMEOUT):
                while not predicate():
                    self.check_loops()
                    await asyncio.sleep(0.001)
        except TimeoutError:
            raise AssertionError(
                f"never {what or 'happened'}: said {self.said}, waiting "
                f"{self.activity.queued_prompts}, told {self.told()}"
            ) from None

    async def rest(self) -> None:
        """Until nothing runs or waits, and stays so."""
        await self.until(lambda: at_rest(self.controller), "came to rest")
        await self.turn_over()
        await self.until(lambda: at_rest(self.controller), "stayed at rest")
        self.check_loops()

    async def turn_over(self) -> None:
        """Let everything that can go on without waiting do so."""
        for _ in range(20):
            await asyncio.sleep(0)

    @property
    def said(self) -> list[str]:
        return self.model.said

    def told(self) -> list[str]:
        """What the user was told in so many words."""
        return self.view.shown("note", "warning", "error", "cancelled")

    async def close(self) -> None:
        try:
            if self.controller.running:
                await self.rest()
                assert not self.activity.busy, "busy with nothing running"
                assert self.activity.prompt_state != "running", "a row left spinning"
            assert self.broken == []
        finally:
            self.controller.running = False
            for loop in self.loops:
                loop.cancel()
            await asyncio.gather(
                *self.loops, *running_tasks(self.controller), return_exceptions=True
            )


@asynccontextmanager
async def staged(runtime=Runtime, *, ready: bool = True):
    stage = Stage(runtime)
    if ready:
        open_for_messages(stage.controller)
    stage.loops = start_loops(stage.controller)
    try:
        await stage.turn_over()  # The loops wait for something to do, as in an idle session.
        yield stage
    except BaseException:
        stage.controller.running = False
        for task in (*stage.loops, *running_tasks(stage.controller)):
            task.cancel()
        raise
    await stage.close()


@asynccontextmanager
async def staged_command(stage):
    """A command that holds the queue for as long as this lasts, without a busy session."""
    running = Hold()

    async def slow(_argument):
        await running.wait()

    stage.handle("/slow", slow)
    stage.command("/slow")
    async with running:
        yield


def scenario(test):
    """Run an async test in a loop of its own."""
    from functools import wraps

    @wraps(test)
    def run(*args, **kwargs):
        asyncio.run(test(*args, **kwargs))

    return run


# --- Each send mode at each point of a turn ---

QUEUED = [["first"], [], ["second"], []]
BY_ITSELF = [["first"], ["second"], []]


@pytest.mark.parametrize(
    "mode, point, requests",
    [
        ("steering", "starting", [["first", "second"], []]),
        ("steering", "streaming", [["first"], ["second"]]),
        ("steering", "tool", [["first"], ["second"]]),
        ("steering", "answering", QUEUED),
        ("steering", "finishing", QUEUED),
        ("queue", "starting", QUEUED),
        ("queue", "streaming", QUEUED),
        ("queue", "tool", QUEUED),
        ("queue", "finishing", QUEUED),
        ("interrupt", "starting", [["second"], []]),
        ("interrupt", "streaming", BY_ITSELF),
        ("interrupt", "tool", BY_ITSELF),
        ("interrupt", "finishing", QUEUED),
    ],
)
@scenario
async def test_a_message_sent_at_any_point_of_a_turn_reaches_the_model_once(mode, point, requests):
    async with staged() as stage:
        stage.send("first")
        async with stage.hold(f"{point} first"):
            stage.send("second", mode)
        await stage.rest()
        assert stage.model.requests == requests
        assert stage.model.stopped == (["first"] if mode == "interrupt" else [])
        assert stage.told() == (["cancelled"] if mode == "interrupt" else [])


@pytest.mark.parametrize("mode", MODES)
@scenario
async def test_a_message_sent_before_its_turn_has_begun_runs_once(mode):
    """In the same input batch as the one before it, with the session idle."""
    async with staged() as stage:
        stage.send("first")
        stage.send("second", mode)
        await stage.rest()
        assert stage.said == ["first", "second"]
        assert stage.told() == []


@pytest.mark.parametrize("mode", MODES)
@scenario
async def test_a_message_sent_while_a_cancelled_turn_unwinds_runs_next(mode):
    async with staged() as stage:
        stage.send("first")
        stopping = stage.hold("stopping first")
        async with stage.hold("tool first"):
            stage.ctrl_c()
            async with stopping:
                stage.send("second", mode)
                assert stage.activity.queued_prompts == ["second"]
        await stage.rest()
        assert stage.model.turns == ["first", "second"]
        assert stage.said == ["first", "second"]
        assert stage.told() == ["cancelled"]


@pytest.mark.parametrize("mode", MODES)
@scenario
async def test_a_message_sent_as_a_turn_fails_runs_or_is_said_to_be_dropped(mode):
    """An interrupt redirects the model, so it outlives the failure; the rest depended on it."""
    async with staged() as stage:
        stage.model.errors["first"] = RuntimeError("provider down")
        stage.send("first")
        async with stage.hold("failing first"):
            stage.send("second", mode)
        await stage.rest()
        if mode == "interrupt":
            assert stage.said == ["first", "second"]
        else:
            assert stage.said == ["first"]
            assert len(stage.view.shown("error")) == 1
            assert stage.told()[-1] == CLEARED.format(1)


@pytest.mark.parametrize(
    "error",
    [
        RuntimeError("provider down"),
        ModelHTTPError(429, "test:local", {"error": {"message": "usage limit reached"}}),
    ],
    ids=["error", "limit"],
)
@scenario
async def test_a_turn_that_fails_drops_what_waited_says_so_and_the_next_runs(error):
    async with staged() as stage:
        stage.model.errors["first"] = error
        owners = [Owner(), Owner()]
        stage.send("first")
        async with stage.hold("answering first"):
            stage.send("waits", "queue", owners[0])
            stage.send("too late to steer", "steering", owners[1])
        await stage.rest()
        assert stage.said == ["first"]
        assert CLEARED.format(2) in stage.told()
        assert len(stage.view.shown("error")) == 1
        assert [owner.heard for owner in owners] == [["dropped"], ["dropped"]]
        stage.send("next")
        await stage.rest()
        assert stage.said == ["first", "next"]


# --- Order ---


@scenario
async def test_steering_goes_ahead_of_what_is_queued_and_each_keeps_its_order():
    async with staged() as stage:
        stage.send("first")
        async with stage.hold("tool first"):
            stage.send("queued 1", "queue")
            stage.send("steer 1", "steering")
            stage.send("queued 2", "queue")
            stage.send("steer 2", "steering")
            assert stage.activity.queued_prompts == ["queued 1", "steer 1", "queued 2", "steer 2"]
        await stage.rest()
        assert stage.model.turns == ["first", "queued 1", "queued 2"]
        assert stage.said == ["first", "steer 1", "steer 2", "queued 1", "queued 2"]


@scenario
async def test_steering_too_late_for_its_turn_joins_the_next_one_queued():
    async with staged() as stage:
        stage.send("first")
        async with stage.hold("finishing first"):
            stage.send("queued", "queue")
            stage.send("steer", "steering")
        await stage.rest()
        assert stage.model.requests == [["first"], [], ["queued", "steer"], []]


@scenario
async def test_the_same_words_sent_twice_are_two_messages():
    async with staged() as stage:
        stage.send("go on")
        async with stage.hold("tool go on"):
            stage.send("go on", "queue")
            stage.send("go on", "steering")
            stage.send("go on", "steering")
        await stage.rest()
        assert stage.model.requests == [["go on"], ["go on", "go on"], ["go on"], []]


# --- Interrupts ---


@scenario
async def test_an_interrupt_drops_what_waited_says_so_and_keeps_what_follows_it():
    async with staged() as stage:
        waiting, interrupt, after = Owner(), Owner(), Owner()
        stage.send("first")
        async with stage.hold("tool first"):
            stage.send("queued", "queue", waiting)
            stage.send("steer", "steering")
            stage.send("stop, do this", "interrupt", interrupt)
            stage.send("then this", "queue", after)
        await stage.rest()
        assert stage.said == ["first", "stop, do this", "then this"]
        assert stage.told() == [CLEARED.format(2), "cancelled"]
        assert (waiting.heard, interrupt.heard, after.heard) == (
            ["dropped"],
            ["started"],
            ["started"],
        )


@scenario
async def test_the_second_of_two_interrupts_wins_and_the_first_is_said_to_be_dropped():
    async with staged() as stage:
        first, second = Owner(), Owner()
        stage.send("working")
        stopping = stage.hold("stopping working")
        async with stage.hold("streaming working"):
            stage.send("do this", "interrupt", first)
            async with stopping:
                stage.send("no, this", "interrupt", second)
        await stage.rest()
        assert stage.said == ["working", "no, this"]
        assert stage.model.stopped == ["working"]
        assert stage.told() == [CLEARED.format(1), "cancelled"]
        assert (first.heard, second.heard) == (["dropped"], ["started"])


@scenario
async def test_ctrl_c_after_an_interrupt_stops_both():
    async with staged() as stage:
        stage.send("working")
        stopping = stage.hold("stopping working")
        async with stage.hold("streaming working"):
            stage.send("do this", "interrupt")
            async with stopping:
                stage.ctrl_c()
        await stage.rest()
        assert stage.said == ["working"]
        assert stage.told() == [CLEARED.format(1), "cancelled"]


@scenario
async def test_a_failure_after_an_interrupted_turn_still_drops_what_depended_on_it():
    """Sparing the queue is for the turn that was interrupted, not for the ones after it."""
    async with staged() as stage:
        stage.model.errors["second"] = RuntimeError("provider down")
        stage.send("first")
        async with stage.hold("tool first"):
            stage.send("second", "interrupt")
        async with stage.hold("answering second"):
            stage.send("depends on second", "queue")
        await stage.rest()
        assert stage.said == ["first", "second"]
        assert stage.told()[-1] == CLEARED.format(1)


# --- `!commands` ---


def shell(source: str) -> str:
    return f"!{shlex.quote(sys.executable)} -c {shlex.quote(source)}"


@scenario
async def test_steering_sent_during_a_shell_command_waits_for_a_turn_of_its_own(tmp_path):
    async with staged() as stage:
        finish = tmp_path / "finish"
        wait = f"while not pathlib.Path({str(finish)!r}).exists(): time.sleep(0.005)"
        stage.send(shell(f"import pathlib, time; print('up', flush=True)\n{wait}"), "shell")
        await stage.until(lambda: stage.view.shown("turn_event"), "printed")
        stage.send("look at that", "steering")
        await stage.turn_over()
        assert stage.said == [] and stage.activity.busy
        finish.touch()
        await stage.rest()
        assert stage.said == ["look at that"]
        shown = [name for name, _args in stage.view.calls]
        assert shown.index("shell_result") < shown.index("turn_started")


@pytest.mark.parametrize("mode", ["interrupt", "ctrl_c"])
@scenario
async def test_a_shell_command_is_stopped_and_what_is_sent_next_runs(mode):
    async with staged() as stage:
        stage.send(shell("import time; print('up', flush=True); time.sleep(600)"), "shell")
        await stage.until(lambda: stage.view.shown("turn_event"), "printed")
        if mode == "ctrl_c":
            stage.send("waits")
            stage.ctrl_c()
        stage.send("next", "interrupt" if mode == "interrupt" else "queue")
        await stage.rest()
        assert stage.said == ["next"]
        cancelled = "Command cancelled; the model was not told about it."
        dropped = [CLEARED.format(1)] if mode == "ctrl_c" else []
        assert stage.told() == [*dropped, cancelled]


@scenario
async def test_ctrl_c_as_a_shell_commands_result_is_recorded_ends_its_row():
    async with staged() as stage:
        recording = Hold()

        async def record_shell(_run):
            await recording.wait()

        stage.model.record_shell = record_shell
        stage.send(shell("pass"), "shell")
        async with recording:
            stage.ctrl_c()
        await stage.rest()
        assert stage.activity.prompt_state != "running"
        assert stage.view.shown("cancelled", "warning")


# --- Ctrl+C ---


@pytest.mark.parametrize("point", ["starting", "streaming", "tool", "finishing"])
@scenario
async def test_ctrl_c_stops_the_turn_drops_what_waits_and_no_more(point):
    async with staged() as stage:
        owner = Owner()
        stage.send("first")
        async with stage.hold(f"{point} first"):
            stage.send("queued", "queue", owner)
            stage.send("steer", "steering")
            stage.ctrl_c()
            stage.send("next")
        await stage.rest()
        assert stage.model.turns == ["first", "next"]
        assert stage.model.stopped == ["first"]
        assert stage.said[-1] == "next" and not {"queued", "steer"} & set(stage.said)
        assert stage.told() == [CLEARED.format(2), "cancelled"]
        assert owner.heard == ["dropped"]


@scenario
async def test_ctrl_c_before_the_turn_begins_drops_the_message_and_says_so():
    async with staged() as stage:
        stage.send("first")
        stage.ctrl_c()
        assert not stage.activity.busy
        stage.send("next")
        await stage.rest()
        assert stage.said == ["next"]
        assert stage.told() == [CLEARED.format(1), "cancelled"]


@scenario
async def test_ctrl_c_twice_stops_one_turn_once():
    async with staged() as stage:
        stage.send("first")
        stopping = stage.hold("stopping first")
        async with stage.hold("tool first"):
            stage.ctrl_c()
            async with stopping:
                stage.ctrl_c()
        await stage.rest()
        assert stage.model.stopped == ["first"]
        assert stage.told() == ["cancelled"]


@scenario
async def test_ctrl_c_as_a_reload_holds_up_a_message_stops_it():
    async with staged() as stage:
        reload = Hold()
        reload_before_next_message(stage.controller, reload.wait)
        stage.send("first")
        async with reload:
            stage.ctrl_c()
            assert stage.activity.busy  # Until the reload is over.
            stage.send("next")
        await stage.rest()
        assert stage.said == ["next"]
        assert stage.told() == ["cancelled"]


@scenario
async def test_an_interrupt_as_a_reload_holds_up_a_message_goes_instead_of_it():
    async with staged() as stage:
        reload, owner = Hold(), Owner()
        reload_before_next_message(stage.controller, reload.wait)
        stage.send("first", owner=owner)
        async with reload:
            stage.send("waits")
            stage.send("no, this", "interrupt")
        await stage.rest()
        assert stage.said == ["no, this"]
        assert stage.told() == [CLEARED.format(1), "cancelled"]
        assert owner.heard == ["dropped"]


@scenario
async def test_a_turn_out_of_time_drops_what_waited_and_not_what_is_sent_since():
    async with staged() as stage:
        stage.send("first")
        async with stage.hold("tool first"):
            stage.send("waits")
            stage.controller.stop_turn()
            stage.send("next")
        await stage.rest()
        assert stage.said == ["first", "next"]
        assert stage.told() == [CLEARED.format(1), "cancelled"]


@pytest.mark.parametrize("journaled", [True, False])
@scenario
async def test_ctrl_c_as_a_turn_stopped_for_a_move_settles_leaves_nothing_to_carry_on(journaled):
    async with staged() as stage:
        settling, nodes = Hold(), iter(["before", "after" if journaled else "before"])
        stage.controller._active_node = lambda: next(nodes)
        stage.view.after_turn = settling.wait
        stage.send("first")
        async with stage.hold("tool first"):
            moving = asyncio.create_task(stage.controller.settle_for_handoff())
            async with settling:
                stage.ctrl_c()
        assert await moving is False
        assert stage.controller.queue.waiting == []
        stage.controller.resume_here()
        await stage.rest()
        assert stage.said == ["first"]


@scenario
async def test_an_interrupt_outlives_the_time_limit_of_the_turn_it_stopped():
    async with staged() as stage:
        stage.send("first")
        stopping = stage.hold("stopping first")
        async with stage.hold("tool first"):
            stage.send("instead", "interrupt")
            async with stopping:
                stage.controller.stop_turn()
        await stage.rest()
        assert stage.said == ["first", "instead"]


# --- Steering a provider takes before it shows it ---


@pytest.mark.parametrize("ending", ["done", "failed", "ctrl_c", "interrupt"])
@scenario
async def test_steering_taken_mid_step_is_shown_once_however_the_turn_ends(ending):
    async with staged(SteeredMidStep) as stage:
        if ending == "failed":
            stage.model.errors["first"] = RuntimeError("provider down")
        stage.send("first")
        steered = stage.hold("steered first")
        async with stage.hold("streaming first"):
            stage.send("steer", "steering")
        async with steered:
            # The provider has it; the panel says it is not in the conversation yet.
            assert stage.said == ["first", "steer"]
            assert stage.activity.queued_prompts == ["steer"]
            assert "steer" not in stage.view.shown("user")
            if ending == "ctrl_c":
                stage.ctrl_c()
            elif ending == "interrupt":
                stage.send("no, this", "interrupt")
        await stage.rest()
        after = ["no, this"] if ending == "interrupt" else []
        assert stage.said == ["first", "steer", *after]
        assert stage.view.shown("user") == ["steer"]
        # It was sent, so nothing may call it dropped.
        assert not any(line.startswith("Cleared") for line in stage.told())


@scenario
async def test_steering_repeated_after_ctrl_c_is_a_message_of_its_own():
    async with staged(SteeredMidStep) as stage:
        stage.send("first")
        steered, stopping = stage.hold("steered first"), stage.hold("stopping first")
        async with stage.hold("streaming first"):
            stage.send("go on", "steering")
        async with steered:
            stage.ctrl_c()
            async with stopping:
                stage.send("go on", "steering")
        await stage.rest()
        assert stage.said == ["first", "go on", "go on"]


@pytest.mark.parametrize("ending", ["failed", "ctrl_c"])
@scenario
async def test_steering_a_real_run_took_before_it_ended_stays_in_the_conversation_once(ending):
    """The request that carried it never got an answer, and nobody typed it again."""
    from pydantic_ai import Agent
    from pydantic_ai.messages import UserPromptPart
    from pydantic_ai.models.function import DeltaToolCall, FunctionModel

    from pcode.live import AgentRuntime

    requests = []
    async with staged() as stage:

        async def model(messages, _info):
            requests.append(
                [
                    part.content
                    for message in messages
                    for part in message.parts
                    if isinstance(part, UserPromptPart)
                    and not part.content.startswith(("<", "[pcode]"))
                ]
            )
            if len(requests) == 1:
                yield {0: DeltaToolCall(name="look", json_args="{}")}
                return
            if len(requests) == 2:
                await stage.model.work("unanswered")
                raise ValueError("provider down")
            yield "Done."

        agent = Agent(FunctionModel(stream_function=model))

        @agent.tool_plain
        async def look() -> str:
            await stage.model.work("looking")
            return "seen"

        stage.controller.runtime = AgentRuntime(agent)
        stage.send("first")
        unanswered = stage.hold("unanswered")
        async with stage.hold("looking"):
            stage.send("steer", "steering")
        async with unanswered:
            if ending == "ctrl_c":
                stage.ctrl_c()
        await stage.rest()
        assert stage.view.shown("user") == ["steer"]
        stage.command("/continue")
        await stage.rest()
        assert requests == [["first"], ["first", "steer"], ["first", "steer"]]


# --- Slash commands holding the queue ---


@pytest.mark.parametrize("ending", ["done", "refused", "crashed"])
@scenario
async def test_a_message_behind_a_command_waits_for_it_and_runs_however_it_ends(ending):
    async with staged() as stage:
        running = Hold()

        async def slow(_argument):
            await running.wait()
            if ending != "done":
                raise {"refused": ValueError, "crashed": RuntimeError}[ending]("no good")

        stage.handle("/slow", slow)
        stage.command("/slow")
        stage.send("first")
        async with running:
            stage.send("second")
            await stage.turn_over()
            assert stage.said == []
            assert stage.activity.busy
        await stage.rest()
        assert stage.said == ["first", "second"]
        assert len(stage.view.shown("error")) == (ending != "done")


@pytest.mark.parametrize("sent", ["idle", "as a turn ends"])
@scenario
async def test_ctrl_c_while_a_command_runs_drops_what_waited_and_the_next_message_runs(sent):
    """An idle session has the message in hand already, held up by the command."""
    async with staged() as stage:
        running = Hold()

        async def slow(_argument):
            await running.wait()

        stage.handle("/slow", slow)
        before = []
        if sent == "as a turn ends":
            before = ["first"]
            stage.send("first")
            async with stage.hold("finishing first"):
                stage.command("/slow")
                await stage.turn_over()
                stage.send("waits")
            await stage.until(lambda: "after_turn" in stage.view.shown("after_turn"), "ended")
        else:
            stage.command("/slow")
            stage.send("waits")
        async with running:
            await stage.turn_over()
            stage.ctrl_c()
            stage.send("next")
        await stage.rest()
        assert stage.said == [*before, "next"]
        assert CLEARED.format(1) in stage.told()


@scenario
async def test_a_slow_commands_end_leaves_the_turn_that_started_since_busy(monkeypatch):
    """Ctrl+C gives up waiting for `/usage`, whose thread goes on, and a message is sent."""
    async with staged() as stage:
        started, finish = threading.Event(), threading.Event()

        def usage_report(_target):
            started.set()
            assert finish.wait(TIMEOUT)
            return ["usage"]

        monkeypatch.setattr("pcode.usage.usage_report", usage_report)
        stage.command("/usage claude")
        try:
            await stage.until(started.is_set, "started")
            stage.ctrl_c()
            stage.send("next")
            async with stage.hold("tool next"):
                finish.set()
                await stage.until(lambda: "usage" in stage.told(), "reported")
                await stage.turn_over()
                assert stage.activity.busy
                assert stage.activity.prompt_state == "running"
        finally:
            finish.set()


@scenario
async def test_ctrl_c_gives_up_waiting_for_a_browser_that_never_opens(monkeypatch):
    async with staged() as stage:
        switching = Hold()
        monkeypatch.setattr("pcode.live_browser_button.switch", lambda *_args: switching.wait())
        opening = asyncio.create_task(stage.controller.set_live_browser(True))
        async with switching:
            stage.send("waits")
            await stage.turn_over()
            assert stage.said == []
            stage.ctrl_c()
            stage.send("next")
            await stage.rest()
            assert stage.said == ["next"]
        await opening


# --- Compaction ---


@pytest.mark.parametrize("ending", ["done", "failed"])
@scenario
async def test_messages_behind_a_compaction_run_after_it_or_are_said_to_be_dropped(ending):
    async with staged() as stage:
        if ending == "failed":
            stage.model.description = None  # What comes back cannot be used.
        compacting = stage.hold("compacting")
        stage.command("/compact")
        stage.send("first")
        async with compacting:
            stage.send("second", "steering")
            stage.send("third", "interrupt")
            await stage.turn_over()
            assert stage.said == []
        await stage.rest()
        if ending == "done":
            assert stage.said == ["first", "second", "third"]
        else:
            assert stage.said == []
            assert CLEARED.format(3) in stage.told()
        stage.send("next")
        await stage.rest()
        assert stage.said[-1] == "next"


@scenario
async def test_a_message_sent_as_a_cancelled_compaction_unwinds_still_runs():
    async with staged() as stage:
        compacting, stopping = stage.hold("compacting"), stage.hold("stopping compaction")
        stage.command("/compact")
        async with compacting:
            stage.ctrl_c()
            async with stopping:
                stage.send("next")
        await stage.rest()
        assert stage.said == ["next"]


@scenario
async def test_continue_sent_idle_goes_ahead_of_messages_sent_after_it():
    async with staged() as stage:
        stage.model.errors["first"] = RuntimeError("provider down")
        stage.send("first")
        await stage.rest()
        stage.command("/continue")
        stage.send("second")
        await stage.rest()
        assert stage.said == ["first", CONTINUE, "second"]


@scenario
async def test_a_compaction_asked_for_during_a_side_thread_merge_runs_after_it():
    async with staged() as stage:
        merging, compacting = Hold(), stage.hold("compacting")
        async with side_thread_merge(stage.controller, merging):
            async with merging:
                stage.command("/compact")
                stage.send("next")
                await stage.turn_over()
                assert not compacting.reached.is_set() and stage.said == []
        async with compacting:
            await stage.turn_over()
            assert stage.said == []
        await stage.rest()
        assert stage.said == ["next"]


@scenario
async def test_ctrl_c_drops_a_compaction_waiting_for_a_side_thread_merge():
    async with staged() as stage:
        merging, compacting = Hold(), stage.hold("compacting")
        async with side_thread_merge(stage.controller, merging):
            async with merging:
                stage.command("/compact")
                stage.ctrl_c()
        await stage.rest()
        assert not compacting.reached.is_set()


@scenario
async def test_a_move_waits_for_a_side_thread_merge():
    async with staged() as stage:
        merging = Hold()
        async with side_thread_merge(stage.controller, merging):
            async with merging:
                moving = asyncio.create_task(stage.controller.settle_for_handoff())
                await stage.turn_over()
                assert not moving.done()
        await moving
        stage.controller.resume_here()


@scenario
async def test_no_branch_change_starts_in_a_session_that_is_moving():
    async with staged() as stage:
        await stage.controller.settle_for_handoff()
        with pytest.raises(ValueError, match="moving to another process"):
            stage.controller.side_questions.check_bridge("thread")
        with pytest.raises(ValueError, match="moving to another process"):
            await stage.controller.navigate_tree("node")
        stage.controller.resume_here()


@scenario
async def test_a_side_thread_merge_waits_for_a_running_command():
    async with staged() as stage:
        merging = Hold()
        merging.go()
        async with staged_command(stage):
            async with side_thread_merge(stage.controller, merging):
                await stage.turn_over()
                assert not merging.reached.is_set()
                stage.ctrl_c()  # Gives up on the command, so the merge goes ahead.
        assert merging.reached.is_set()


@scenario
async def test_the_conversation_changes_branch_one_at_a_time():
    async with staged() as stage:
        switching = Hold()
        stage.model.navigate = lambda *_args, **_options: switching.wait()
        tree = asyncio.create_task(stage.controller.navigate_tree("node"))
        async with switching:
            with pytest.raises(ValueError, match="already changing branch"):
                stage.controller.side_questions.check_bridge("thread")
            with pytest.raises(ValueError, match="already changing branch"):
                await stage.controller.navigate_tree("other")
            stage.activity.turn_outcome = "failed"
            stage.activity.failed_auth_provider = "claude"
            assert not stage.controller.auth_retry.possible("claude")
        await tree


# --- Editing a prompt already sent ---


def editable(stage) -> list[str]:
    """Turn "t1" can be edited; the prompts the model was asked before the switch."""
    asked: list[str] = []

    async def navigate(identity, *, edit=False):
        assert (identity, edit) == ("t1", True)
        assert stage.model.live == 0, "switched under a running turn"
        asked.extend(stage.model.turns)
        return "first"

    stage.model.tree = SimpleNamespace(nodes={"t1": SimpleNamespace(kind="turn")}, active="t1")
    stage.model.navigate = navigate
    return asked


@pytest.mark.parametrize("point", ["starting", "tool", "finishing"])
@scenario
async def test_an_edited_prompt_replaces_the_running_turn(point):
    async with staged() as stage:
        before = editable(stage)
        stage.send("first")
        async with stage.hold(f"{point} first"):
            stage.send("follow-up")
            editing = asyncio.create_task(stage.controller.edit_prompt("t1", "better"))
            await stage.turn_over()
        await editing
        await stage.rest()
        assert before == ["first"]
        assert stage.model.turns == ["first", "better"]
        assert "follow-up" not in stage.said
        assert CLEARED.format(1) in stage.told()


@scenario
async def test_an_edited_prompt_goes_ahead_of_one_sent_while_the_turn_stops():
    async with staged() as stage:
        editable(stage)
        stopping = stage.hold("stopping first")
        stage.send("first")
        async with stage.hold("tool first"):
            editing = asyncio.create_task(stage.controller.edit_prompt("t1", "better"))
            async with stopping:
                stage.send("later")
        await editing
        await stage.rest()
        assert stage.model.turns == ["first", "better", "later"]


@scenario
async def test_an_edited_prompt_is_sent_when_nothing_runs():
    async with staged() as stage:
        editable(stage)
        stage.send("first")
        await stage.rest()
        await stage.controller.edit_prompt("t1", "better")
        await stage.rest()
        assert stage.model.turns == ["first", "better"]


@scenario
async def test_an_edited_prompt_waits_for_compaction_to_stop():
    async with staged() as stage:
        editable(stage)
        compacting, stopping = stage.hold("compacting"), stage.hold("stopping compaction")
        stage.command("/compact")
        async with compacting:
            editing = asyncio.create_task(stage.controller.edit_prompt("t1", "better"))
            async with stopping:
                await stage.turn_over()
                assert not editing.done()
        await editing
        await stage.rest()
        assert stage.said == ["better"]


@pytest.mark.parametrize("by", ["ctrl_c", "interrupt"])
@scenario
async def test_an_edit_waiting_for_the_turn_to_stop_can_be_given_up(by):
    async with staged() as stage:
        editable(stage)
        stage.send("first")
        stopping = stage.hold("stopping first")
        async with stage.hold("tool first"):
            editing = asyncio.create_task(stage.controller.edit_prompt("t1", "better"))
            async with stopping:
                if by == "ctrl_c":
                    stage.ctrl_c()
                else:
                    stage.send("instead", "interrupt")
        with pytest.raises(ValueError, match="cancelled"):
            await editing
        await stage.rest()
        assert stage.model.turns == (["first"] if by == "ctrl_c" else ["first", "instead"])


@scenario
async def test_an_edit_outlives_the_pane_that_sent_it():
    async with staged() as stage:
        editable(stage)
        stage.send("first")
        stopping = stage.hold("stopping first")
        async with stage.hold("tool first"):
            editing = asyncio.create_task(stage.controller.edit_prompt("t1", "better"))
            async with stopping:
                editing.cancel()  # As `Peer.close` does to what it was answering.
        await asyncio.gather(editing, return_exceptions=True)
        await stage.until(lambda: "better" in stage.model.turns, "sent the edit")
        await stage.rest()


@scenario
async def test_an_edit_that_cannot_be_made_stops_nothing():
    async with staged() as stage:
        editable(stage)
        stage.send("first")
        async with stage.hold("tool first"):
            with pytest.raises(ValueError, match="no longer in this conversation"):
                await stage.controller.edit_prompt("gone", "better")
        await stage.rest()
        assert stage.model.stopped == []


@scenario
async def test_a_waiting_message_is_taken_back_until_a_model_has_it():
    async with staged() as stage:
        owner = Owner()
        stage.send("first")
        async with stage.hold("tool first"):
            stage.send("second", "queue", owner)
            stage.send("third", "steering")
            assert stage.controller.take_back("second") == "queue"
            assert stage.activity.queued_prompts == ["third"]
            assert owner.heard == ["dropped"]
            assert stage.controller.take_back("first") is None
            stage.controller.submit("check the work", "queue", source="schedule")
            assert stage.controller.take_back("check the work") is None
        await stage.rest()
        assert stage.controller.take_back("third") is None
        assert stage.said == ["first", "third", "check the work"]


@scenario
async def test_ctrl_c_before_a_continue_starts_leaves_no_row_running():
    async with staged() as stage:
        stage.send("first")
        await stage.rest()
        stage.command("/continue")
        async with staged_command(stage):  # So the turn cannot start yet.
            stage.ctrl_c()
        await stage.rest()
        assert stage.said == ["first"]
        assert CLEARED.format(1) in stage.told()
        assert stage.activity.prompt_state != "running"


@scenario
async def test_ctrl_c_as_a_reload_holds_up_a_continue_leaves_no_row_running():
    async with staged() as stage:
        stage.send("first")
        await stage.rest()
        reload = Hold()
        reload_before_next_message(stage.controller, reload.wait)
        stage.controller.continue_turn("")
        async with reload:
            stage.ctrl_c()
        await stage.rest()
        assert stage.said == ["first"] and stage.told() == ["cancelled"]
        assert stage.activity.prompt_state == "cancelled"


# --- MCP work ---


@pytest.fixture
def docs_server():
    from pcode.mcp import config_path

    path = config_path()
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps({"mcpServers": {"docs": {"url": "https://example.com/mcp"}}}))


@pytest.mark.parametrize("ending", ["done", "failed", "ctrl_c"])
@scenario
async def test_messages_behind_an_mcp_enable_run_after_it_or_are_said_to_be_dropped(
    docs_server, ending
):
    async with staged() as stage:
        if ending == "failed":
            stage.model.mcp.error = RuntimeError("sign-in refused")
        enabling = stage.hold("enabling docs")
        stage.command("/mcp enable docs")
        stage.send("first")
        async with enabling:
            stage.send("second", "steering")
            await stage.turn_over()
            assert stage.said == []
            if ending == "ctrl_c":
                stage.ctrl_c()
        await stage.rest()
        if ending == "done":
            assert stage.said == ["first", "second"]
        else:
            assert stage.said == []
            assert CLEARED.format(2) in stage.told()
        stage.send("next")
        await stage.rest()
        assert stage.said[-1] == "next"


@pytest.mark.parametrize("ending", ["done", "failed"])
@scenario
async def test_steering_sent_after_an_mcp_enable_waits_for_it_while_the_turn_goes_on(
    docs_server, ending
):
    async with staged() as stage:
        if ending == "failed":
            stage.model.mcp.error = RuntimeError("sign-in refused")
        stage.send("first")
        enabling = stage.hold("enabling docs")
        async with stage.hold("streaming first"):
            stage.send("before", "steering")
            stage.command("/mcp enable docs")
            stage.send("after", "steering")
        async with enabling:
            await stage.until(lambda: stage.view.shown("turn_ended"), "ended the turn")
            await stage.turn_over()
            assert stage.said == ["first", "before"]
            assert stage.activity.queued_prompts == ["after"]
        await stage.rest()
        # Failing, it takes nothing with it: the turn's messages were not waiting on it.
        assert stage.said == ["first", "before", "after"]


@pytest.mark.parametrize("command", ["/mcp enable docs", "/compact"])
@scenario
async def test_a_command_that_ends_beside_a_turn_leaves_the_session_busy(docs_server, command):
    async with staged() as stage:
        stage.send("first")
        async with stage.hold("tool first"):
            stage.command(command)
            done = "MCP 'docs' enabled" if command.startswith("/mcp") else "unavailable"
            await stage.until(
                lambda: any(done in line for line in stage.told()),
                "answered",
            )
            await stage.turn_over()
            assert stage.activity.busy
        await stage.rest()
        assert stage.said == ["first"]


@scenario
async def test_a_saved_mcp_disable_says_both_things_in_one_banner(docs_server):
    """A second banner would replace the first before anyone read it."""
    async with staged() as stage:
        stage.command("/mcp enable docs")
        await stage.rest()
        stage.command("/mcp disable docs --save")
        await stage.rest()
        assert stage.view.shown("flash")[1:] == ["MCP 'docs' disabled. Now off by default."]


@scenario
async def test_ctrl_c_before_an_mcp_enable_starts_cancels_it_and_what_waited(docs_server):
    async with staged() as stage:
        stage.command("/mcp enable docs")
        stage.send("use docs")
        stage.ctrl_c()
        stage.send("next")
        await stage.rest()
        assert stage.said == ["next"]
        assert stage.model.mcp.enabled == {}
        assert stage.told()[:2] == [
            "Pending MCP enable command cancelled.",
            CLEARED.format(1),
        ]


@scenario
async def test_a_message_sent_right_after_ctrl_c_on_mcp_work_still_runs(docs_server):
    async with staged() as stage:
        stage.command("/mcp enable docs")
        async with stage.hold("enabling docs"):
            stage.ctrl_c()
            stage.send("next")
        await stage.rest()
        assert stage.said == ["next"]


@scenario
async def test_mcp_work_cancelled_by_itself_drops_what_waited_on_it_and_no_more(docs_server):
    """The app's Cancel button, which leaves everything else alone."""
    async with staged() as stage:
        stage.command("/mcp enable docs")
        async with stage.hold("enabling docs"):
            stage.send("use docs")
            stage.controller.mcp_servers.cancel()
            stage.send("next")
        await stage.rest()
        assert stage.said == ["next"]
        assert stage.told().count(CLEARED.format(1)) == 1


@scenario
async def test_messages_waiting_on_mcp_work_outlive_a_move_that_stops_it(docs_server):
    """They go along with the session, or run here should it stay after all."""
    async with staged() as stage:
        stage.command("/mcp enable docs")
        async with stage.hold("enabling docs"):
            stage.send("next")
            await stage.controller.settle_for_handoff()
            assert stage.activity.queued_prompts == ["next"] and stage.said == []
            stage.controller.resume_here()
        await stage.rest()
        assert stage.said == ["next"]
        assert not any(line.startswith("Cleared") for line in stage.told())


@scenario
async def test_steering_reaches_its_turn_after_a_pending_mcp_enable_was_cancelled(docs_server):
    """Nothing of the cancelled one is left to hold back steering sent before the next."""
    async with staged() as stage:
        async with staged_command(stage):  # So the enable stays pending.
            stage.command("/mcp enable docs")
            stage.ctrl_c()
        stage.send("first")
        enabling = stage.hold("enabling docs")
        async with stage.hold("starting first"):  # Before it has looked for steering at all.
            stage.send("before", "steering")
            stage.command("/mcp enable docs")
            stage.send("after", "steering")
        async with enabling:
            await stage.until(lambda: stage.view.shown("turn_ended"), "ended the turn")
            assert stage.said == ["first", "before"]
        await stage.rest()
        assert stage.said == ["first", "before", "after"]


@pytest.mark.parametrize("ending", ["done", "ctrl_c"])
@scenario
async def test_servers_on_by_default_wait_for_the_one_being_turned_on(
    docs_server, monkeypatch, ending
):
    """A resume ends with them, whatever the user turned on meanwhile. Ctrl+C stops both."""
    monkeypatch.setattr("pcode.mcp.default_servers", lambda: ["usual"])
    async with staged() as stage:
        servers, usual = stage.controller.mcp_servers, stage.hold("enabling usual")
        servers.set_enabled("docs", True)
        async with stage.hold("enabling docs"):
            servers.start_defaults()
            stage.send("waits")
            if ending == "ctrl_c":
                stage.ctrl_c()
                stage.send("next")
        if ending == "done":
            async with usual:
                await stage.turn_over()
                assert stage.said == [] and stage.activity.busy
        else:
            stage.holds.clear()
        await stage.rest()
        assert stage.said == (["next"] if ending == "ctrl_c" else ["waits"])
        assert list(stage.model.mcp.enabled) == ([] if ending == "ctrl_c" else ["docs", "usual"])


@scenario
async def test_a_move_given_up_on_as_the_turn_unwinds_continues_it():
    async with staged() as stage:
        stage.send("first")
        stopping = stage.hold("stopping first")
        async with stage.hold("tool first"):
            moving = asyncio.create_task(stage.controller.settle_for_handoff())
            async with stopping:
                moving.cancel()
                await asyncio.gather(moving, return_exceptions=True)
                assert stage.controller.turns.to_continue
        stage.controller.resume_here()


@scenario
async def test_a_turn_waiting_to_go_on_after_a_move_keeps_the_session_busy():
    """So Ctrl+C reaches it: with nothing queued, only this turn is left to stop."""
    async with staged() as stage:
        nodes = iter(["before", "after"])
        stage.controller._active_node = lambda: next(nodes)
        stage.send("first")
        async with stage.hold("tool first"):
            assert await stage.controller.settle_for_handoff()
        assert stage.activity.busy
        stage.ctrl_c()
        assert not stage.activity.busy
        stage.controller.resume_here()
        await stage.rest()
        assert stage.said == ["first"]


@pytest.mark.parametrize("sent", ["unwinding", "settled"])
@scenario
async def test_an_interrupt_during_a_move_replaces_the_turn_it_stopped(sent, monkeypatch):
    monkeypatch.setattr("pcode.controller.interrupted_turn", lambda _runtime: True)
    async with staged() as stage:
        nodes = iter(["before", "after", "after", "after"])
        stage.controller._active_node = lambda: next(nodes)
        stage.send("first")
        stopping = stage.hold("stopping first")
        async with stage.hold("tool first"):
            moving = asyncio.create_task(stage.controller.settle_for_handoff())
            async with stopping:
                if sent == "unwinding":
                    stage.send("no, this", "interrupt")
        await moving
        if sent == "settled":
            stage.send("no, this", "interrupt")
        stage.controller.resume_here()
        await stage.rest()
        assert stage.model.turns == ["first", "no, this"]


@scenario
async def test_default_servers_asked_for_after_a_cancel_still_start(docs_server, monkeypatch):
    monkeypatch.setattr("pcode.mcp.default_servers", lambda: ["usual"])
    async with staged() as stage:
        servers, unwinding, enable = stage.controller.mcp_servers, Hold(), stage.model.mcp.enable

        async def slow_to_stop(name, **options):
            if name != "docs":
                return await enable(name, **options)
            try:
                await asyncio.Event().wait()
            finally:
                await unwinding.wait()

        monkeypatch.setattr(stage.model.mcp, "enable", slow_to_stop)
        servers.set_enabled("docs", True)
        await asyncio.sleep(0)
        servers.cancel()
        async with unwinding:
            servers.start_defaults()
        await stage.until(lambda: "usual" in stage.model.mcp.enabled, "enabled the usual one")
        await stage.rest()


@scenario
async def test_default_servers_wait_out_a_move_and_start_if_it_is_not_made(
    docs_server, monkeypatch
):
    monkeypatch.setattr("pcode.mcp.default_servers", lambda: ["usual"])
    async with staged() as stage:
        servers = stage.controller.mcp_servers
        await stage.controller.settle_for_handoff()
        servers.start_defaults()
        assert servers.task is None
        stage.controller.resume_here()
        await stage.until(lambda: "usual" in stage.model.mcp.enabled, "enabled the usual one")
        await stage.rest()


@scenario
async def test_a_slow_commands_end_leaves_mcp_work_beside_it_busy(docs_server, monkeypatch):
    monkeypatch.setattr("pcode.usage.usage_report", lambda _target: ["usage"])
    async with staged() as stage:
        stage.command("/mcp enable docs")
        async with stage.hold("enabling docs"):
            stage.command("/usage claude")
            await stage.until(lambda: "usage" in stage.told(), "reported")
            await stage.turn_over()
            assert stage.activity.busy


# --- Signing in ---


@pytest.mark.parametrize("ending", ["done", "failed", "ctrl_c"])
@scenario
async def test_a_message_sent_during_a_sign_in_waits_for_it(monkeypatch, ending):
    from pcode import codex_login
    from pcode.auth import LoginError

    browser = Hold()

    async def login(**_options):
        await browser.wait()
        if ending == "failed":
            raise LoginError("The browser said no.")

    monkeypatch.setattr(codex_login, "login", login)
    async with staged() as stage:
        stage.command("/login openai-codex")
        async with browser:
            stage.send("first")
            await stage.turn_over()
            assert stage.said == [] and stage.activity.busy
            if ending == "ctrl_c":
                stage.ctrl_c()
                stage.send("next")
        await stage.rest()
        assert stage.said == (["next"] if ending == "ctrl_c" else ["first"])
        assert (CLEARED.format(1) in stage.told()) == (ending == "ctrl_c")


# --- Startup ---


@scenario
async def test_messages_and_commands_sent_during_startup_run_in_order_once_it_is_done():
    async with staged(ready=False) as stage:
        ran = []
        stage.handle("/mark", lambda _argument: ran.append(list(stage.said)))
        stage.send("first")
        stage.command("/mark")
        stage.send("second", "steering")
        await stage.turn_over()
        assert stage.said == [] and ran == []
        finish_startup(stage.controller)
        await stage.rest()
        assert stage.said == ["first", "second"]
        assert ran == [[]]  # Ahead of the messages, as it always goes.


@scenario
async def test_ctrl_c_during_startup_drops_what_was_typed_and_the_next_message_runs():
    async with staged(ready=False) as stage:
        stage.send("first")
        await stage.turn_over()
        stage.ctrl_c()
        stage.send("next")
        finish_startup(stage.controller)
        await stage.rest()
        assert stage.said == ["next"]
        assert CLEARED.format(1) in stage.told()


@scenario
async def test_a_startup_that_fails_says_what_it_dropped_and_refuses_the_next():
    from pcode.controller import STARTUP_FAILED

    async with staged(ready=False) as stage:
        early, late = Owner(), Owner()
        stage.send("early", owner=early)
        finish_startup(stage.controller, RuntimeError("no key"))
        await stage.rest()
        assert stage.told() == ["no key", CLEARED.format(1)]
        stage.send("late", owner=late)
        await stage.rest()
        assert stage.said == []
        assert stage.told()[2:] == [CLEARED.format(1), STARTUP_FAILED]
        assert (early.heard, late.heard) == (["dropped"], ["dropped"])


@pytest.mark.parametrize("command", ["/continue", "/compact", "/mcp enable docs"])
@scenario
async def test_a_command_refused_after_a_failed_startup_leaves_the_session_idle(command):
    from pcode.controller import STARTUP_FAILED

    async with staged(ready=False) as stage:
        finish_startup(stage.controller, RuntimeError("no key"))
        stage.command(command)
        await stage.rest()
        assert stage.told() == ["no key", STARTUP_FAILED]
        assert not stage.activity.busy


@scenario
async def test_a_command_ctrl_c_drops_is_named():
    async with staged() as stage:
        running, ran = Hold(), []

        async def slow(_argument):
            await running.wait()

        stage.handle("/slow", slow)
        stage.handle("/mark", lambda _argument: ran.append("mark"))
        stage.command("/slow")
        stage.command("/mark")
        async with running:
            stage.ctrl_c()
        await stage.rest()
        assert ran == []
        assert [line for line in stage.told() if "/mark" in line] == ["Not run: /mark"]


@scenario
async def test_a_failed_turn_keeps_the_commands_that_were_waiting():
    """As docs/commands.md says: only the messages may have depended on it."""
    async with staged() as stage:
        ran = []
        stage.handle("/mark", lambda _argument: ran.append("mark"))
        stage.model.errors["first"] = RuntimeError("provider down")
        stage.send("first")
        async with stage.hold("answering first"):
            command = staged_command(stage)
            await command.__aenter__()
            stage.command("/mark")
        await stage.until(lambda: stage.view.shown("after_turn"), "ended the turn")
        await command.__aexit__(None, None, None)
        await stage.rest()
        assert ran == ["mark"]


# --- Turns that start on their own ---


async def finished_job(stage, directory) -> str:
    """A background job the model started, ended; the notice of it starts with this."""
    jobs = stage.model.jobs
    job = jobs.launch(f"{shlex.quote(sys.executable)} -c pass", cwd=directory, background=True)

    def ended() -> bool:
        jobs.refresh()
        return not job.running

    await stage.until(ended, "ended the job")
    return f"[{job.id}]"


@pytest.mark.parametrize("mode", MODES)
@pytest.mark.parametrize("first", ["job", "typed"])
@scenario
async def test_a_job_that_ends_as_a_message_is_typed_starts_one_turn_and_loses_neither(
    tmp_path, first, mode
):
    async with staged() as stage:
        job = await finished_job(stage, tmp_path)
        if first == "typed":
            stage.send("typed", mode)
        await poll_jobs(stage.controller)
        if first == "job":
            stage.send("typed", mode)
        await stage.rest()
        await poll_jobs(stage.controller)
        await stage.rest()
        await poll_jobs(stage.controller)
        await stage.rest()
        said = ["typed" if text == "typed" else job in text for text in stage.said]
        assert said == (["typed", True] if first == "typed" else [True, "typed"])


@scenario
async def test_ctrl_c_drops_a_job_wake_up_and_says_so(tmp_path):
    async with staged() as stage:
        await finished_job(stage, tmp_path)
        # The watcher asks for the turn; Ctrl+C lands before the queue is looked at.
        async with staged_command(stage):
            await poll_jobs(stage.controller)
            stage.ctrl_c()
        await stage.rest()
        await poll_jobs(stage.controller)
        await stage.rest()
        assert stage.said == []
        assert CLEARED.format(1) in stage.told()


@scenario
async def test_a_job_finishing_after_a_stop_waits_for_the_next_message(tmp_path):
    async with staged() as stage:
        stage.send("first")
        async with stage.hold("tool first"):
            stage.ctrl_c()
        await stage.rest()
        await finished_job(stage, tmp_path)
        await poll_jobs(stage.controller)
        await stage.rest()
        assert stage.said == ["first"]
        # A `!command` is not a word to the model, so it stays stopped.
        stage.send(shell("pass"), "shell")
        await stage.rest()
        await poll_jobs(stage.controller)
        await stage.rest()
        assert stage.said == ["first"]
        # Still news to the model, whose next request takes it (this one's never does).
        stage.send("second")
        await stage.rest()
        await poll_jobs(stage.controller)
        await stage.rest()
        assert stage.said[:2] == ["first", "second"]
        assert len(stage.said) == 3 and "[j1]" in stage.said[2]


@pytest.mark.parametrize("status, woken", [("cancelled", False), ("completed", True)])
@scenario
async def test_a_turn_stopped_in_an_earlier_process_still_holds_job_wake_ups(
    tmp_path, status, woken
):
    async with staged() as stage:
        # As a restarted host finds the conversation, with the job taken back.
        node = SimpleNamespace(kind="turn", status=status)
        stage.model.tree = SimpleNamespace(active="t1", nodes={"t1": node})
        await finished_job(stage, tmp_path)
        await poll_jobs(stage.controller)
        await stage.rest()
        assert bool(stage.said) is woken


@scenario
async def test_stopping_a_shell_command_leaves_job_wake_ups_on(tmp_path):
    async with staged() as stage:
        stage.send(shell("import time; print('up', flush=True); time.sleep(600)"), "shell")
        await stage.until(lambda: stage.view.shown("turn_event"), "printed")
        stage.ctrl_c()
        await stage.rest()
        job = await finished_job(stage, tmp_path)
        await poll_jobs(stage.controller)
        await stage.rest()
        assert len(stage.said) == 1 and job in stage.said[0]


@scenario
async def test_a_provider_wake_up_runs_once_and_beside_a_typed_message():
    async with staged() as stage:
        stage.model.wakes = 1
        stage.controller.on_provider_wake()
        stage.controller.on_provider_wake()
        assert len(stage.activity.queued_prompts) == 1
        stage.send("typed")
        await stage.rest()
        assert stage.model.turns == [PROVIDER_WAKE, "typed"]


@scenario
async def test_a_provider_wake_up_a_turn_took_over_leaves_the_session_idle():
    async with staged() as stage:
        stage.send("typed")
        async with stage.hold("tool typed"):
            stage.controller.on_provider_wake()  # Gone by the time the queue gets to it.
        await stage.rest()
        assert stage.model.turns == ["typed"]
        assert not stage.activity.busy


# --- Ending ---


@pytest.mark.parametrize("running", ["turn", "nothing"])
@scenario
async def test_ending_the_session_runs_nothing_more_and_says_what_was_dropped(running):
    async with staged() as stage:
        owners = [Owner(), Owner()]

        def end():
            stage.send("queued", "queue", owners[0])
            stage.send("steer", "steering", owners[1])
            stop_session(stage.controller)

        if running == "turn":
            stage.send("first")
            async with stage.hold("tool first"):
                end()
        else:
            async with staged_command(stage):
                end()
        await stage.turn_over()
        assert stage.said == (["first"] if running == "turn" else [])
        assert stage.model.stopped == (["first"] if running == "turn" else [])
        assert CLEARED.format(2) in stage.told()
        assert [owner.heard for owner in owners] == [["dropped"], ["dropped"]]
