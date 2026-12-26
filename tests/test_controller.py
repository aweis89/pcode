"""The parts of the session controller, tested without a terminal."""

import asyncio
from datetime import datetime, timezone
from types import SimpleNamespace

from turns import begin_turn

from pcode.controller import SessionController
from pcode.message_queue import Message, MessageQueue
from pcode.queue_holds import HoldKind, QueueHolds
from pcode.running_turn import Stop, Turns
from pcode.ui import Activity


def panel():
    return SimpleNamespace(queued_prompts=[], queued_modes=[], queued=0)


def message_queue(activity=None) -> MessageQueue:
    return MessageQueue(activity or panel(), QueueHolds())


def test_queue_keeps_the_panel_in_step():
    activity = panel()
    queue = message_queue(activity)
    queue.put("one", "queue")
    queue.put("two", "steering")
    queue.put("again", "continue", first=True)
    assert activity.queued_prompts == ["again", "one", "two"]
    assert activity.queued_modes == ["continue", "queue", "steering"]
    assert activity.queued == len(queue.waiting) == 3
    message = queue.take()
    assert (message.text, message.mode, message.owner) == ("again", "continue", None)
    assert activity.queued_prompts == ["one", "two"] and activity.queued == 2


def test_a_queued_messages_owner_hears_when_it_is_dropped_and_keeps_its_place():
    class Owner:
        def __init__(self):
            self.heard = []

        def started(self):
            self.heard.append("started")

        def dropped(self):
            self.heard.append("dropped")

    queue = message_queue()
    mine, other = Owner(), Owner()
    queue.put("mine", "queue", owner=mine)
    queue.put("steer me", "steering")
    queue.put("first", "continue", first=True, owner=other)
    # Reordering keeps each message's owner with it.
    assert queue.take_steering() == ["steer me"]
    assert [queue.take().owner for _ in range(2)] == [other, mine]
    queue.put("mine", "queue", owner=mine)
    assert queue.drop_messages() == 1
    assert mine.heard == ["dropped"] and other.heard == []


def test_steering_is_taken_out_of_line_and_the_rest_keep_their_order():
    activity = panel()
    queue = message_queue(activity)
    queue.put("queued first", "queue")
    queue.put("steer me", "steering")
    queue.put("queued second", "queue")
    assert queue.take_steering() == ["steer me"]
    assert activity.queued_prompts == ["queued first", "queued second"]
    assert activity.queued == 2
    assert [queue.take().text for _ in range(2)] == ["queued first", "queued second"]


def test_taken_steering_says_when_it_was_sent():
    queue = message_queue()
    before = datetime.now(timezone.utc)
    queue.put("steer me", "steering")
    after = datetime.now(timezone.utc)
    [steer] = queue.take_steering()
    assert steer == "steer me"
    assert before <= datetime.fromisoformat(steer.sent_at) <= after


def test_steering_a_provider_has_leaves_the_panel_as_it_is_shown_and_no_other_like_it():
    activity = panel()
    queue = message_queue(activity)
    queue.put("go on", "steering")
    [sent] = queue.take_steering(keep_visible=True)
    queue.put("go on", "steering")
    assert activity.queued_prompts == ["go on", "go on"]
    assert [message.text for message in queue.waiting] == ["go on"]
    queue.steering_shown(sent)
    queue.steering_shown(sent)
    assert activity.queued_prompts == ["go on"] and queue.take_steering() == ["go on"]
    # Dropping counts only what no model had, and a late showing changes nothing.
    queue.put("again", "steering")
    [sent] = queue.take_steering(keep_visible=True)
    assert queue.drop_messages() == 0 and activity.queued_prompts == []
    queue.put("again", "steering")
    queue.steering_shown(sent)
    assert activity.queued_prompts == ["again"]


def test_two_like_messages_a_provider_has_leave_the_panel_one_at_a_time():
    activity = panel()
    queue = message_queue(activity)
    queue.put("go on", "steering")
    queue.put("go on", "steering")
    first, second = queue.take_steering(keep_visible=True)
    queue.steering_shown(first)
    assert activity.queued_prompts == ["go on"]
    queue.steering_shown(second)
    assert activity.queued_prompts == []


def test_a_turn_is_cancelled_once_and_ctrl_c_overrides_any_other_stop():
    async def run():
        turns = Turns()
        turn = turns.take(Message("first", "queue"))
        task = turns.run(asyncio.Event().wait())
        assert turns.ask_to_stop(Stop.MOVE)
        turns.cancel()
        assert not turns.ask_to_stop(Stop.INTERRUPT) and turn.stop is Stop.MOVE
        turns.cancel()  # Would interrupt what the first one is saving.
        assert task.cancelling() == 1
        assert turns.ask_to_stop(Stop.CTRL_C) and turn.stop is Stop.CTRL_C
        await asyncio.gather(task, return_exceptions=True)
        assert not turns.running
        turns.end()
        assert not turns.ask_to_stop(Stop.MOVE)
        turns.settle()
        await turns.settled()

    asyncio.run(run())


def test_a_message_dropped_as_it_became_ready_is_not_taken():
    async def run():
        queue = message_queue()
        ready = asyncio.create_task(queue.message_ready())
        await asyncio.sleep(0)
        queue.put("dropped", "queue")
        assert queue.drop_messages() == 1
        await asyncio.sleep(0)
        assert not ready.done()
        queue.put("after", "queue")
        await ready
        assert queue.take().text == "after"

    asyncio.run(run())


def test_two_holders_of_a_kind_do_not_release_each_other():
    holds = QueueHolds()
    first, second = holds.take(HoldKind.HISTORY), holds.take(HoldKind.HISTORY)
    first.release()
    first.release()
    assert holds.held(HoldKind.HISTORY) and holds.held() and not holds.held(HoldKind.MCP)
    second.release()
    assert not holds.held()


class Session:
    """A controller over a stand-in job registry, shown on a view that keeps what it was told."""

    def __init__(self, asides: int = 0) -> None:
        self.shown: list[tuple[str, str]] = []
        self.policies: list[str] = []
        self.released = 0
        self.redraws = 0
        self.activity = Activity()
        jobs = self

        class Jobs:
            @property
            def cancel_policy(self):
                return jobs.policies[-1] if jobs.policies else "detach"

            @cancel_policy.setter
            def cancel_policy(self, policy):
                jobs.policies.append(policy)

            def release_waits(self):
                jobs.release()

        self.controller = SessionController(self, self.activity, SimpleNamespace(jobs=Jobs()))
        self.controller.side_questions.asides.cancel = lambda: asides

    def release(self) -> None:
        self.released += 1

    def redraw(self) -> None:
        self.redraws += 1

    def user(self, text: str) -> None:
        self.shown.append(("user", text))

    def note(self, text: str) -> None:
        self.shown.append(("note", text))

    def flash(self, text: str) -> None:
        self.shown.append(("flash", text))

    def warning(self, text: str) -> None:
        self.shown.append(("warning", text))

    def cancelled(self) -> None:
        self.shown.append(("cancelled", ""))


async def turn(controller: SessionController) -> asyncio.Event:
    """Start a stand-in turn that runs until cancelled or released."""
    release = asyncio.Event()
    begin_turn(controller, release.wait())
    await asyncio.sleep(0)
    return release


def test_interrupt_cancels_the_turn_but_keeps_its_own_message():
    async def run():
        session = Session()
        controller = session.controller
        await turn(controller)
        controller.submit("waiting behind the turn", "queue")
        controller.submit("do this instead", "interrupt")
        # The shell wait is abandoned, not killed: the model is being redirected.
        assert session.policies == ["detach"]
        task = controller.turns.task
        assert task.cancelling()
        assert ("note", "Cleared 1 queued message(s).") in session.shown
        assert session.activity.queued_prompts == ["do this instead"]
        await asyncio.gather(task, return_exceptions=True)
        controller.turns.end()
        controller.turn_ended(False)
        assert session.activity.queued_prompts == ["do this instead"]
        assert session.activity.busy

    asyncio.run(run())


def test_a_failed_turn_drops_what_was_queued_behind_it():
    async def run():
        session = Session()
        controller = session.controller
        controller.submit("next", "queue")
        controller.turn_ended(False)
        assert session.activity.queued_prompts == [] and not session.activity.busy
        controller.submit("next", "queue")
        controller.turn_ended(True)
        assert session.activity.queued_prompts == ["next"] and session.activity.busy

    asyncio.run(run())


def test_messages_waiting_with_nothing_running_are_reported_once(caplog):
    from pcode.controller import STALL_SECONDS

    session = Session()
    controller = session.controller
    controller.queue.put("never taken", "queue")
    controller.holds.take(HoldKind.MCP)
    with caplog.at_level("WARNING", logger="pcode.controller"):
        controller._check_stalled_queue(now=100.0)
        controller._check_stalled_queue(now=100.0 + STALL_SECONDS - 1)
        assert not caplog.records
        controller._check_stalled_queue(now=100.0 + STALL_SECONDS)
        controller._check_stalled_queue(now=200.0 + STALL_SECONDS)
    [record] = caplog.records
    assert "mcp=held" in record.getMessage()
    assert "consume is not running" in record.getMessage()
    # Once the queue drains, a later stall is reported afresh.
    controller.queue.drop_messages()
    controller._check_stalled_queue(now=300.0)
    assert controller._stalled_since is None and not controller._stall_reported


def test_steering_releases_a_shell_wait_only_while_a_turn_runs():
    async def run():
        session = Session()
        controller = session.controller
        controller.submit("idle, so it just queues", "steering")
        assert session.released == 0
        release = await turn(controller)
        controller.submit("look at this", "steering")
        assert session.released == 1
        assert controller.take_steering() == ["idle, so it just queues", "look at this"]
        assert session.shown == [("user", "idle, so it just queues"), ("user", "look at this")]
        assert session.redraws == 1 and session.activity.prompt == "look at this"
        release.set()

    asyncio.run(run())


def test_steering_peek_respects_modes_mcp_ordering_and_queue_resets():
    session = Session()
    controller = session.controller
    controller.queue.put("queued", "queue")
    controller.queue.put("interrupt", "interrupt")
    assert not controller.has_steering()
    controller.queue.put("before enable", "steering")
    assert controller.has_steering()
    controller.command("/mcp enable docs")
    controller.queue.put("after enable", "steering")
    assert controller.has_steering()
    assert controller.has_steering()  # Peeking doesn't consume or render anything.
    assert [m.text for m in controller.queue.waiting[2:]] == ["before enable", "after enable"]
    assert session.shown == [] and session.redraws == 0
    assert controller.take_steering() == ["before enable"]
    assert not controller.has_steering()
    assert controller.take_steering() == []
    controller.queue.drop_commands()
    assert controller.has_steering()
    assert controller.take_steering() == ["after enable"]
    assert not controller.has_steering()

    controller.queue.put("discarded", "steering")
    assert controller.has_steering()
    controller.clear_queue()
    assert not controller.has_steering()
    controller.queue.put("fresh generation", "steering")
    assert controller.has_steering()
    assert controller.take_steering() == ["fresh generation"]
    assert not controller.has_steering()


def test_cancel_stops_work_then_side_questions_then_just_says_so():
    async def run():
        session = Session()
        controller = session.controller
        await turn(controller)
        controller.submit("queued", "queue")
        controller.cancel()
        task = controller.turns.task
        assert session.policies == ["stop"] and task.cancelling()
        assert session.shown == [("note", "Cleared 1 queued message(s).")]
        await asyncio.gather(task, return_exceptions=True)

        session = Session(asides=2)
        session.controller.cancel()
        assert session.shown == [("flash", "Stopped 2 side question(s).")]

        session = Session()
        session.activity.busy = True
        session.controller.cancel()
        assert session.shown == [("cancelled", "")] and not session.activity.busy

    asyncio.run(run())


def test_model_commands_hold_the_session_busy_until_they_start():
    async def run():
        session = Session()
        controller = session.controller
        controller.open_queue()
        controller.command("/compact keep the plan", tag="popup")
        controller.command("/mcp enable docs")
        assert session.activity.busy and controller.holds.held(HoldKind.COMMAND)
        command = await controller.queue.next_command()
        assert (command.text, command.idle, command.tag) == (
            "/compact keep the plan",
            True,
            "popup",
        )
        controller.refresh_busy()
        # The MCP command behind it still holds the session.
        assert session.activity.busy
        controller.queue.command_finished(command)
        assert controller.holds.held(HoldKind.COMMAND)
        controller.clear_queue()
        assert session.shown == [("warning", "Pending MCP enable command cancelled.")]
        assert not controller.queue.busy and not controller.holds.held(HoldKind.COMMAND)
        # It still comes out, for whoever sent it to hear that it did not run.
        command = await controller.queue.next_command()
        assert command.text == "/mcp enable docs" and command.dropped
        controller.refresh_busy()
        assert not session.activity.busy

    asyncio.run(run())


def test_the_terminal_owns_exactly_the_commands_it_reserves():
    """Skills and extension commands may not take a terminal command's name."""
    from pcode.app import PreviewApp
    from pcode.controller import TERMINAL_COMMANDS

    app = PreviewApp()
    owned = {command.name for command in app.controller.registry.commands}
    terminal = {
        name
        for command in app.registry.commands
        if command.name not in owned
        for name in (command.name, *command.aliases)
    }
    assert terminal == TERMINAL_COMMANDS


def test_run_turn_mirrors_run_status_and_responding_to_activity():
    """Hosted sessions (which do not run stream_display) still keep activity.status current."""
    from pcode.host import MirroredActivity
    from pcode.runtime import RunStatus, TextDelta

    pushed: list[str] = []
    seen_during_event: list[str] = []

    class View:
        def turn_started(self, text: str, *, echo: bool = True) -> None:
            pass

        def turn_event(self, event) -> None:
            seen_during_event.append(activity.status)

        def turn_ended(self) -> None:
            pass

        def redraw(self) -> None:
            pass

        def session_changed(self) -> None:
            pass

    class Runtime:
        session = None
        recovery_blocked = None

        async def stream(self, text):
            yield RunStatus("Waiting on command · j8…")
            yield RunStatus("Waiting for model…")
            yield TextDelta("hi")
            yield TextDelta(" there")
            yield RunStatus("Running command · ls…")
            yield TextDelta("done")

    activity = MirroredActivity(
        lambda changes: pushed.append(changes["status"]) if "status" in changes else None
    )
    controller = SessionController(View(), activity, Runtime())

    async def run():
        ok = await controller.run_turn("check build")
        assert ok is True

    asyncio.run(run())
    assert seen_during_event == [
        "Waiting on command · j8…",
        "Waiting for model…",
        "Responding…",
        "Responding…",
        "Running command · ls…",
        "Responding…",
    ]
    # Repeated TextDeltas must not push duplicate "Responding…" deltas,
    # and re-entering Responding… after a mid-turn tool call pushes again.
    assert pushed == [
        "",
        "Waiting for model…",
        "Waiting on command · j8…",
        "Waiting for model…",
        "Responding…",
        "Running command · ls…",
        "Responding…",
        "",
    ]
