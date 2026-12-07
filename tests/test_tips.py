"""A new session's capability tips: their wording, and the editor's top border."""

import asyncio
import re
from contextvars import copy_context
from io import StringIO
from types import SimpleNamespace
from unittest.mock import Mock

from prompt_toolkit.application.current import set_app
from prompt_toolkit.data_structures import Size
from prompt_toolkit.input import create_pipe_input
from prompt_toolkit.output.vt100 import Vt100_Output
from rich.console import Console

from pcode import ui
from pcode.app import PreviewApp
from pcode.commands import CommandRegistry
from pcode.controller import TERMINAL_COMMANDS
from pcode.preferences import save_preferences
from pcode.tips import TIPS, capability_tips, tip_fragments
from pcode.ui import Activity, create_prompt

EVERY_COMMAND = {name for tip in TIPS for name in re.findall(r"`(/[\w:-]+)", tip.on + tip.off)}
FEATURES = sorted({tip.feature for tip in TIPS if tip.feature})


def test_a_feature_tip_follows_whether_it_is_on():
    on = capability_tips(dict.fromkeys(FEATURES, True), EVERY_COMMAND)
    off = capability_tips(dict.fromkeys(FEATURES, False), EVERY_COMMAND)
    assert "Ask me to test a page: I can drive your browser" in on
    assert "Run `/browser attach` to let me drive your open Chrome" in off
    assert not any("/browser attach" in tip for tip in on)
    # On, a feature that is only status says nothing; every off wording says how to turn it on.
    assert not any("/sandbox" in tip for tip in on)
    assert all(tip.off in off for tip in TIPS if tip.feature)
    # Tips with no feature show either way.
    always = [tip.on for tip in TIPS if not tip.feature]
    assert all(tip in on and tip in off for tip in always)


def test_a_tip_that_cannot_be_acted_on_is_left_out():
    # A feature this session cannot turn on (an extension that is not installed).
    features = dict.fromkeys(FEATURES, False) | {"manager": None}
    tips = capability_tips(features, EVERY_COMMAND)
    assert not any("manager" in tip for tip in tips)
    # An unknown feature is treated the same way.
    assert not any("/advisor" in tip for tip in capability_tips({}, EVERY_COMMAND))
    # A command that is not registered here (/btw in Conductor).
    without = capability_tips(dict.fromkeys(FEATURES, True), EVERY_COMMAND - {"/btw"})
    assert without and not any("/btw" in tip for tip in without)


def test_tips_fit_the_row_and_mark_their_commands():
    for tip in TIPS:
        for text in (tip.on, tip.off):
            assert len(text) <= 78, text
            assert text.count("`") % 2 == 0, text
            assert not text.endswith("."), text
    assert tip_fragments("Run `/mcp` to connect", "s", "c") == [
        ("s", "Run "),
        ("c", "/mcp"),
        ("s", " to connect"),
    ]
    assert tip_fragments("`/btw` asks", "s", "c") == [("c", "/btw"), ("s", " asks")]


def _prompt(columns, **kwargs):
    stream = StringIO()
    app = PreviewApp(console=Console(file=stream, width=columns, color_system=None))
    output = Vt100_Output(stream, lambda: Size(rows=24, columns=columns), enable_cpr=False)
    return create_prompt(
        CommandRegistry(),
        transcript=app.transcript,
        on_submit=lambda text: None,
        output=output,
        **kwargs,
    )


def _layout(session):
    """The session's `PromptLayout`, from the render hook it registered."""
    return session.app.after_render._handlers[-1].__self__


def _editor_top(session, columns):
    # Controls cache their text per frame, which only a real redraw counts.
    session.app.render_counter += 1
    with set_app(session.app):
        session.app.renderer.render(session.app, session.app.layout)
    screen = session.app.renderer._last_screen
    rows = [
        "".join(screen.data_buffer[row][col].char for col in range(columns)).rstrip()
        for row in range(screen.height)
    ]
    return [row for row in rows if row.startswith("┌")][-1]


def test_a_new_session_shows_a_tip_until_it_has_a_name(monkeypatch):
    now = [100.0]
    monkeypatch.setattr(ui, "monotonic", lambda: now[0])
    monkeypatch.setattr(ui.random, "randrange", lambda _: 0)
    title = [""]
    asked = []

    def tips():
        asked.append(now[0])
        return ["Run `/mcp` to connect your MCP servers", "Second tip", "x" * 200]

    async def run():
        with create_pipe_input() as pipe:
            activity = Activity()
            session = _prompt(
                60,
                activity=activity,
                session_title=lambda: title[0],
                session_tips=tips,
                input=pipe,
            )
            top = lambda: _editor_top(session, 60)  # noqa: E731
            assert top().startswith("┌─ ✦ Second tip ─")
            # Drawing again asks for nothing: the tips are read once per change.
            top()
            assert asked == [100.0]
            # The next tip is due ten seconds on; one too long for the pane is cut.
            now[0] += ui.TIP_SECONDS
            cut = top()
            assert cut.startswith("┌─ ✦ xxxx") and cut.endswith("… ─┐") and len(cut) == 60
            now[0] += ui.TIP_SECONDS
            assert top().startswith("┌─ ✦ Run /mcp to connect your MCP servers ─")
            # Unsent text holds the tip where it is.
            session.default_buffer.text = "fix the"
            now[0] += 5 * ui.TIP_SECONDS
            assert top().startswith("┌─ ✦ Run /mcp to connect")
            assert len(asked) == 3
            # Emptying the editor does not swap it either: the wait starts again.
            session.default_buffer.text = ""
            assert top().startswith("┌─ ✦ Run /mcp to connect")
            now[0] += ui.TIP_SECONDS
            assert top().startswith("┌─ ✦ Second tip ─")
            # A running turn has the border; once the session has a name, that has it.
            activity.prompt, activity.prompt_state, activity.status = "Fix", "running", "Thinking…"
            assert "tip" not in top()
            activity.prompt_state, activity.status, activity.turn_outcome = "", "", "done"
            title[0] = "Fix the login test"
            assert top().startswith("┌─ ✓ Fix the login test ─")

    asyncio.run(run())


def test_a_tip_alone_wakes_the_prompt_only_when_it_changes(monkeypatch):
    now = [50.0]
    monkeypatch.setattr(ui, "monotonic", lambda: now[0])

    async def run():
        with create_pipe_input() as pipe:
            activity = Activity()
            plans = Mock(wraps=activity.plan_rows)
            activity.plan_rows = plans
            session = _prompt(
                60, activity=activity, session_tips=lambda: ["One", "Two"], input=pipe
            )
            prompt_layout = _layout(session)
            app = session.app
            app.context = copy_context()
            app._is_running = True
            try:
                with set_app(app):
                    # Checking tip animation in after_render reuses this redraw's cache.
                    app._redraw()
                    plans.assert_called_once()
                now[0] += 4
                assert prompt_layout.needs_animation() and not prompt_layout.live_animation()
                assert prompt_layout.refresh_interval() == ui.TIP_SECONDS - 4
                # Typing stops the timer; no tips, no timer either.
                session.default_buffer.text = "x"
                assert not prompt_layout.needs_animation()
            finally:
                app._is_running = False
                await app.cancel_and_wait_for_background_tasks()

            bare = _prompt(60, activity=Activity(), input=pipe)
            _editor_top(bare, 60)
            assert not _layout(bare).needs_animation()
            assert _editor_top(bare, 60) == "┌" + "─" * 58 + "┐"

    asyncio.run(run())


def test_the_controller_gives_tips_only_to_a_new_session(tmp_path, monkeypatch):
    app = PreviewApp(console=Console(file=StringIO(), width=80, color_system=None))
    controller = app.controller
    controller.workspace = tmp_path
    registered = {command.name for command in controller.registry.commands}

    tips = controller.capability_tips()
    assert tips == controller.session_state()["tips"]
    assert "Ask me to spin up sub-agents, even on other providers' models" in tips
    # The terminal's own commands count as there; nothing else unregistered is named.
    assert "`/tree` rewinds to an earlier prompt and branches from there" in tips
    assert any("/diffs" in tip for tip in tips)
    for tip in tips:
        assert set(re.findall(r"`(/[\w:-]+)", tip)) <= registered | TERMINAL_COMMANDS, tip
    # Features follow the session: an advisor that is set changes the wording.
    controller.advisor.name = None
    assert "Run `/advisor` to give me a stronger model to consult" in controller.capability_tips()
    controller.advisor.name = "claude:claude-opus-4-6"
    assert "On a hard call I can consult your advisor model" in controller.capability_tips()

    # A finished turn or a name ends them, as does Conductor and the setting.
    controller.activity.turn_outcome = "done"
    assert controller.capability_tips() == []
    controller.activity.turn_outcome = ""
    controller.activity.prompt_state = "done"  # The local preview leaves no outcome.
    assert controller.capability_tips() == []
    controller.activity.prompt_state = ""
    # A resumed session that never got a name is not new either.
    controller.runtime = SimpleNamespace(session=None, history=[object()])
    assert controller.capability_tips() == []
    controller.runtime = SimpleNamespace(
        session=SimpleNamespace(info=SimpleNamespace(name="", title="Fix it"))
    )
    assert controller.capability_tips() == []
    controller.runtime = None
    controller.conductor_mode = True
    assert controller.capability_tips() == []
    controller.conductor_mode = False
    assert controller.capability_tips()
    save_preferences(tips="off")
    assert controller.capability_tips() == []
    # A feature that cannot be read costs its tips, not the session's state.
    save_preferences(tips="on")
    monkeypatch.setattr(controller, "_tip_features", lambda: 1 / 0)
    assert controller.capability_tips()
