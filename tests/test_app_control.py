"""The user taking the GUI Sandbox's apps over and handing them back."""

import asyncio
from types import SimpleNamespace

import pytest
from pydantic_ai import Agent
from pydantic_ai.models.function import FunctionModel

from pcode import app_control, gui_sandbox
from pcode.app import PreviewApp
from pcode.app_control import HANDBACK_SOURCE, RECORDING_ENDED, RETURNED, TAKEN, USED, AppControl
from pcode.app_control_notes import AppControlNotes
from pcode.ext import ExtensionUI
from pcode.gui_sandbox import gui_sandbox_capability
from pcode.steering import Steering


@pytest.fixture
def control(monkeypatch):
    control = AppControl()
    for where in (app_control, gui_sandbox):
        monkeypatch.setattr(where, "CONTROL", control)
    monkeypatch.setattr("pcode.controller.APP_CONTROL", control)
    monkeypatch.setattr(gui_sandbox, "_POLL_SECONDS", 0.001)
    return control


class App:
    """An app the user holds until `status` has been asked `polls` times."""

    def __init__(self, polls: float, held: bool = True) -> None:
        self.polls, self.held = polls, held
        self.done: list[str] = []

    async def __call__(self, action, params=None):
        if action == "status":
            self.polls -= 1
            return {"ok": True, "paused": self.polls > 0, "held": self.held and self.polls > 0}
        if self.polls > 0:
            return {"ok": False, "code": "paused", "error": "The user took over."}
        self.done.append(action)
        return {"ok": True, "message": "Done.", "tree": "@g1 AXButton", "count": 1}


def call(app, name, *args, pending=lambda: False, model=None, run_id="r", **kwargs):
    pcode = SimpleNamespace(id="ext.gui_sandbox", ui=ExtensionUI(gui_action=app))
    tool = gui_sandbox_capability(pcode).get_toolset().tools[name]
    ctx = SimpleNamespace(
        tool_call_id="c",
        run_id=run_id,
        capabilities={"s": Steering(lambda: [], pending)},
        model=model,
    )
    return asyncio.run(asyncio.wait_for(tool.function(ctx, *args, **kwargs), timeout=10))


def test_looking_waits_for_the_hand_back(control):
    app = App(polls=3)
    assert "@g1" in call(app, "gui_tree")
    assert app.done == ["tree"]


def test_a_click_meant_for_what_was_there_before_is_not_made(control):
    control.report("used")
    app = App(polls=3)
    assert call(app, "gui_click", ref="@g3").startswith("Nothing was done")
    assert control.take_note() is None  # Said once.
    assert app.done == []


def test_a_message_ends_the_wait_and_the_hand_back_then_carries_on(control):
    control.report("taken")
    app = App(polls=float("inf"))
    assert "sent a message" in call(app, "gui_tree", pending=lambda: True)
    assert control.take_return() is None
    control.report("released")
    assert control.take_return() == RETURNED
    assert control.take_return() is None and control.take_note() is None


AGY = SimpleNamespace(system="antigravity")


def test_a_cli_that_limits_calls_stops_waiting_first_and_the_hand_back_carries_on(
    control, monkeypatch
):
    monkeypatch.setattr(gui_sandbox, "MAX_WAIT_SECONDS", 0.02)
    control.report("taken")
    app = App(polls=float("inf"))
    said = call(app, "gui_click", model=AGY, ref="@g3")
    assert "still has it" in said and "sent a message" not in said
    # Asked again, it is told the same at once instead of waiting as long again.
    monkeypatch.setattr(gui_sandbox, "MAX_WAIT_SECONDS", 60)
    assert "still has it" in call(app, "gui_tree", model=AGY)
    assert app.done == []
    control.report("released")
    assert control.take_return() == RETURNED


def test_a_side_question_giving_up_does_not_cost_the_main_turn_its_wait(control, monkeypatch):
    monkeypatch.setattr(gui_sandbox, "MAX_WAIT_SECONDS", 0.02)
    control.report("taken")
    assert "still has it" in call(App(polls=float("inf")), "gui_tree", model=AGY, run_id="side")
    monkeypatch.setattr(gui_sandbox, "MAX_WAIT_SECONDS", 60)
    assert "@g1" in call(App(polls=3), "gui_tree", model=AGY, run_id="main")


def test_a_recording_that_starts_late_is_still_known_to_end_on_a_take_over(control, monkeypatch):
    monkeypatch.setattr(gui_sandbox, "MAX_WAIT_SECONDS", 0.02)

    async def app(action, params=None):
        await asyncio.sleep(60)

    assert "it may be recording" in call(app, "gui_record", "start", model=AGY)
    control.report("taken")
    assert control.take_note() == TAKEN + RECORDING_ENDED


def test_an_action_after_a_late_hand_back_keeps_time_to_finish(control, monkeypatch):
    monkeypatch.setattr(gui_sandbox, "MAX_WAIT_SECONDS", 0.4)
    monkeypatch.setattr(gui_sandbox, "ACT_SECONDS", 0.3)
    started = []

    async def app(action, params=None):
        if action == "status":
            return {"ok": True, "paused": True, "held": True}
        started.append(asyncio.get_running_loop().time())
        return {"ok": False, "code": "paused", "error": "Theirs."}

    async def timed():
        pcode = SimpleNamespace(id="ext.gui_sandbox", ui=ExtensionUI(gui_action=app))
        tool = gui_sandbox_capability(pcode).get_toolset().tools["gui_tree"]
        ctx = SimpleNamespace(tool_call_id="c", run_id="r", capabilities={}, model=AGY)
        said = await tool.function(ctx)
        return said, asyncio.get_running_loop().time() - started[0]

    said, took = asyncio.run(timed())
    assert "still has it" in said and took < 0.35  # Gave up with the action's share unspent.


def test_a_cli_that_limits_calls_still_waits_for_a_quick_hand_back(control):
    app = App(polls=3)
    assert "@g1" in call(app, "gui_tree", model=AGY)
    assert app.done == ["tree"]


def test_a_cli_that_limits_calls_promises_no_hand_back_when_the_user_only_clicked(
    control, monkeypatch
):
    monkeypatch.setattr(gui_sandbox, "MAX_WAIT_SECONDS", 0.02)
    app = App(polls=float("inf"), held=False)
    assert "still using the app" in call(app, "gui_tree", model=AGY)
    control.report("used")
    assert control.take_return() is None


@pytest.mark.parametrize("model", [AGY, None])
def test_only_a_cli_that_limits_calls_gives_up_on_an_unanswered_prompt(control, monkeypatch, model):
    monkeypatch.setattr(gui_sandbox, "MAX_WAIT_SECONDS", 0.02)

    async def app(action, params=None):
        await asyncio.sleep(0.1)
        return {"ok": True, "name": "My", "pid": 1, "windows": 1}

    said = call(app, "gui_launch", "/tmp/My.app", model=model)
    assert said.startswith("Error: Pcode.app has not answered yet" if model else "Launched My")


def test_a_hand_back_the_agent_was_not_waiting_for_starts_nothing(control):
    control.report("taken")
    assert control.take_note() == TAKEN
    control.report("released")
    assert control.take_return() is None


@pytest.mark.parametrize("released_first", [True, False])
def test_a_stop_forgets_the_wait(control, released_first):
    control.gave_up_waiting()
    if released_first:
        control.report("released")
        control.settle()
    else:
        control.settle()
        control.report("released")
    assert control.take_return() is None
    assert control.take_note() == USED


def test_a_host_started_during_the_take_over_still_carries_on(control):
    app = App(polls=float("inf"))  # It never heard `taken`.
    assert "sent a message" in call(app, "gui_tree", pending=lambda: True)
    control.report("released")
    assert control.take_return() == RETURNED


def test_no_hand_back_is_promised_when_the_user_only_clicked(control):
    app = App(polls=float("inf"), held=False)
    assert "yours again" in call(app, "gui_tree", pending=lambda: True)
    control.report("used")
    assert control.take_return() is None


def test_having_looked_since_leaves_nothing_to_say(control):
    control.gave_up_waiting()
    control.report("released")
    call(App(polls=0), "gui_tree")
    assert control.take_return() is None and control.take_note() is None


def test_a_click_is_not_a_look(control):
    control.report("used")
    call(App(polls=0), "gui_click", ref="@g1")
    assert control.take_note() == USED


def test_taking_over_says_that_the_recording_ended_until_it_is_collected(control):
    call(App(polls=0), "gui_record", "start")
    control.report("taken")
    assert control.take_note() == TAKEN + RECORDING_ENDED
    control.report("released")
    assert control.take_note() == USED  # Said once.
    control.report("taken")
    assert control.take_note() is None  # Nor again for the same recording.

    call(App(polls=0), "gui_record", "start")
    control.report("taken")
    call(App(polls=0), "gui_tree")  # Having looked says nothing about the video.
    assert control.take_note() == "[pcode]" + RECORDING_ENDED

    call(App(polls=0), "gui_record", "start")
    control.report("taken")
    call(App(polls=0), "gui_record", "stop")
    assert RECORDING_ENDED not in control.take_note()


def test_the_apps_closing_is_not_a_hand_back(control):
    control.gave_up_waiting()
    control.report("closed")
    assert control.take_return() is None and control.take_note() is None


@pytest.mark.parametrize(
    ("status", "says"),
    [
        ({"ok": True}, "stop and wait for them"),  # An app from before it said who has them.
        ({"ok": False, "code": "unavailable", "error": "No Pcode.app."}, "No Pcode.app."),
    ],
)
def test_an_app_that_cannot_say_is_not_a_hand_back(control, status, says):
    async def app(action, params=None):
        return status if action == "status" else {"ok": False, "code": "paused", "error": "Theirs."}

    assert says in call(app, "gui_tree")
    assert says in call(app, "gui_click", ref="@g1")


def test_use_is_mentioned_once_until_the_agent_acts_again(control):
    control.report("used")
    assert control.take_note() == USED
    control.report("used")
    assert control.take_note() is None
    control.acted()
    assert control.take_note() is None
    control.report("used")
    assert control.take_note() == USED


def test_an_event_from_a_newer_app_is_refused(control):
    with pytest.raises(ValueError, match="Unknown"):
        control.report("shaken")


def test_the_note_goes_with_the_next_request_and_stays_in_the_history(control):
    async def model(messages, info):
        from pydantic_ai.messages import ModelResponse, TextPart

        return ModelResponse([TextPart("ok")])

    control.report("used")
    agent = Agent(FunctionModel(model), capabilities=[AppControlNotes()])
    result = asyncio.run(agent.run("What is on the display?"))
    parts = [part.content for part in result.all_messages()[0].parts]
    assert parts == ["What is on the display?", USED]


def test_an_idle_session_carries_on_when_the_app_comes_back(control, monkeypatch):
    async def scenario():
        controller = PreviewApp(model="test:local").controller
        sent = []
        monkeypatch.setattr(controller, "submit", lambda *a, **kw: sent.append((a, kw)))
        controller.open_queue()
        controller.gui_control("taken")
        control.gave_up_waiting()
        watch = asyncio.create_task(controller.watch_jobs())
        await asyncio.sleep(0.05)
        assert sent == []
        controller.gui_control("released")
        async with asyncio.timeout(5):
            while not sent:
                await asyncio.sleep(0.05)
        watch.cancel()
        assert sent == [((RETURNED, "wake"), {"source": HANDBACK_SOURCE})]

    asyncio.run(scenario())
