"""/btw threads from the running editor: where a draft goes as threads open and close.

A draft is text not yet sent. It stays in the editor whatever opens or closes
around it, and Enter sends it to what the reader sees: the open thread, else the
conversation.
"""

import asyncio
from io import StringIO
from types import SimpleNamespace
from unittest.mock import Mock

import pytest
from prompt_toolkit.input import create_pipe_input
from prompt_toolkit.output import DummyOutput
from rich.console import Console

from pcode.app import PreviewApp
from pcode.aside import Aside, SideReply
from pcode.btw_view import close, open_thread
from pcode.popups import PopupSuperseded
from pcode.ui import create_prompt

HOST = "0123abcd"
CTRL_Q, ESCAPE = "\x11", "\x1b"

pytestmark = pytest.mark.in_process(reason="stands in for the controller")


def side(app):
    """What owns the terminal's side of /btw."""
    return app


def viewer_open(app) -> bool:
    return side(app).aside_view_open


def answer(app, question: str) -> Aside:
    """A side answer that has just arrived."""
    aside = Aside(question=question, answer=f"Re: {question}", activity="")
    aside.settle("answered")
    aside.reply = SideReply(aside.answer)
    app.asides.items.append(aside)
    return aside


class Editor:
    """The app with its editor running; what it sent, and to whom."""

    def __init__(self, app) -> None:
        self.app = app
        self.drawer: str | None = HOST
        self.prompted: list[tuple[str, str]] = []
        self.asked: list[tuple[str, str]] = []
        self.commands: list[str] = []
        self.flashed: list[str] = []
        self.pipe = self.session = self.options = None

    @property
    def draft(self) -> str:
        return self.session.default_buffer.text

    @property
    def shown(self) -> str | None:
        return self.app.activity.btw_thread

    async def until(self, predicate) -> None:
        async with asyncio.timeout(5):
            while not predicate():
                await asyncio.sleep(0.005)

    async def type(self, text: str) -> None:
        self.pipe.send_text(text)
        await self.until(lambda: self.draft.endswith(text))

    async def enter(self) -> None:
        self.pipe.send_text("\r")
        await self.settled()

    async def key(self, key: str) -> None:
        self.pipe.send_text(key)
        await self.settled()

    async def settled(self) -> None:
        """Long enough for whatever the last step set off."""
        await asyncio.sleep(0.1)


@pytest.fixture
def edit(monkeypatch):
    """Run `async def scenario(editor)` against a live editor with a drawer."""

    def edit(scenario) -> Editor:
        async def main():
            console = Console(file=StringIO(), width=100, color_system=None, force_terminal=True)
            app = PreviewApp(model="test:m", runtime=SimpleNamespace(session=None), console=console)
            editor = Editor(app)
            monkeypatch.setattr(type(side(app)), "drawer_host", lambda self: editor.drawer)
            monkeypatch.setattr(app.transcript, "flash", editor.flashed.append)
            app.controller.submit = lambda text, mode: editor.prompted.append((text, mode))
            questions = app.controller.side_questions

            def follow_up(thread, question):
                questions.asides.follows(thread)
                editor.asked.append((thread, question))

            questions.follow_up = follow_up
            command = app.controller.command

            def recorded(text, tag=None):
                editor.commands.append(text)
                command(text, tag)

            app.controller.command = recorded
            with create_pipe_input() as pipe:
                editor.pipe = pipe

                def prompt(*args, **options):
                    editor.options = options
                    editor.session = create_prompt(
                        *args, input=pipe, output=DummyOutput(), **options
                    )
                    return editor.session

                monkeypatch.setattr("pcode.app.create_prompt", prompt)

                async def drive():
                    await editor.until(
                        lambda: editor.session is not None and editor.session.app.is_running
                    )
                    await app.controller.ready.wait()
                    try:
                        await scenario(editor)
                    finally:
                        editor.session.app.exit()

                await asyncio.wait_for(asyncio.gather(app.run_async(), drive()), 20)
            return editor

        return asyncio.run(main())

    return edit


# --- An answer that opens by itself ---


def test_an_answer_opens_by_itself_over_an_empty_editor_and_takes_the_next_reply(edit):
    async def scenario(editor):
        aside = answer(editor.app, "why?")
        editor.app.aside_answered(aside)
        await editor.until(lambda: editor.shown == aside.thread)
        await editor.type("and then?")
        await editor.enter()
        assert editor.asked == [(aside.thread, "and then?")] and not editor.prompted
        assert editor.draft == ""

    edit(scenario)


def test_an_answer_never_opens_over_a_draft_for_the_conversation(edit):
    async def scenario(editor):
        await editor.type("fix the bug")
        editor.app.aside_answered(answer(editor.app, "why?"))
        await editor.settled()
        assert editor.shown is None and editor.commands == [] and editor.draft == "fix the bug"
        await editor.enter()
        assert editor.prompted == [("fix the bug", "steering")] and not editor.asked

    edit(scenario)


def test_a_draft_begun_while_the_answer_waits_to_open_stays_the_conversations(edit):
    async def scenario(editor):
        # The `/btw` it queues is behind this one, which is still running.
        release = asyncio.Event()

        async def busy():
            await release.wait()

        find = editor.app.handle

        def handle(text):
            if text == "/status":
                editor.app.run_next(busy)
                return False
            return find(text)

        editor.app.handle = handle
        editor.app.controller.command("/status", editor.app.popups.stamp())
        await editor.settled()
        editor.app.aside_answered(answer(editor.app, "why?"))
        assert editor.commands == ["/status", "/btw"]
        await editor.type("half a mess")
        release.set()
        await editor.settled()
        assert editor.shown is None and editor.draft == "half a mess"
        await editor.type("age")
        await editor.enter()
        assert editor.prompted == [("half a message", "steering")] and not editor.asked

    edit(scenario)


def test_an_answer_never_replaces_the_thread_being_replied_to(edit):
    async def scenario(editor):
        first = answer(editor.app, "first?")
        open_thread(editor.app.activity, first.thread)
        await editor.type("tell me")
        editor.app.aside_answered(answer(editor.app, "second?"))
        await editor.settled()
        assert editor.shown == first.thread and editor.commands == []
        await editor.type(" more")
        await editor.enter()
        assert editor.asked == [(first.thread, "tell me more")] and not editor.prompted

    edit(scenario)


# --- The reader opening and closing one ---


def test_a_draft_stays_as_ctrl_q_goes_to_a_thread_and_back(edit):
    async def scenario(editor):
        aside = answer(editor.app, "why?")
        await editor.type("a draft")
        await editor.key(CTRL_Q)
        assert editor.shown == aside.thread and editor.draft == "a draft"
        await editor.key(CTRL_Q)
        assert editor.shown is None and editor.draft == "a draft"
        await editor.key(CTRL_Q)
        await editor.enter()
        assert editor.asked == [(aside.thread, "a draft")] and not editor.prompted
        assert editor.draft == "" and editor.shown == aside.thread

    edit(scenario)


def test_escape_leaves_the_thread_and_the_draft_goes_to_the_conversation(edit):
    async def scenario(editor):
        open_thread(editor.app.activity, answer(editor.app, "why?").thread)
        await editor.type("a draft")
        editor.pipe.send_text(ESCAPE)
        await editor.until(lambda: editor.shown is None)
        assert editor.draft == "a draft"
        await editor.enter()
        assert editor.prompted == [("a draft", "steering")] and not editor.asked

    edit(scenario)


def test_a_refused_reply_stays_in_the_editor(edit):
    async def scenario(editor):
        aside = answer(editor.app, "why?")
        open_thread(editor.app.activity, aside.thread)
        aside.status = "running"  # Follow-ups wait for the answer.
        await editor.type("too soon")
        await editor.enter()
        assert editor.draft == "too soon" and len(editor.flashed) == 1
        assert not editor.asked and not editor.prompted
        aside.status = "answered"
        await editor.enter()
        assert editor.asked == [(aside.thread, "too soon")] and editor.draft == ""

    edit(scenario)


def test_a_mistyped_command_stays_in_the_thread(edit):
    async def scenario(editor):
        aside = answer(editor.app, "why?")
        open_thread(editor.app.activity, aside.thread)
        await editor.type("/summerize the lot")
        await editor.enter()
        assert editor.draft == "/summerize the lot" and editor.shown == aside.thread
        assert editor.flashed == ["Unknown command: /summerize"] and editor.commands == []

    edit(scenario)


def test_interrupt_send_is_the_conversations_even_from_a_thread(edit):
    async def scenario(editor):
        open_thread(editor.app.activity, answer(editor.app, "why?").thread)
        editor.options["on_interrupt_submit"]("stop, do this")
        assert editor.prompted == [("stop, do this", "interrupt")] and not editor.asked
        assert editor.shown is None

    edit(scenario)


def test_a_drawer_that_goes_leaves_the_draft_for_the_conversation(edit):
    async def scenario(editor):
        open_thread(editor.app.activity, answer(editor.app, "why?").thread)
        await editor.type("a draft")
        editor.drawer = None
        editor.app.redraw()
        await editor.until(lambda: editor.shown is None)
        assert editor.draft == "a draft" and "Enter goes to the conversation" in editor.flashed[0]
        await editor.enter()
        assert editor.prompted == [("a draft", "steering")] and not editor.asked

    edit(scenario)


def test_the_editor_exiting_closes_the_thread(edit):
    async def scenario(editor):
        open_thread(editor.app.activity, answer(editor.app, "why?").thread)

    assert edit(scenario).shown is None


# --- /merge and /summarize from the thread ---


@pytest.mark.parametrize("elsewhere", [True, False])
def test_a_merge_closes_its_own_thread_only(edit, elsewhere):
    async def scenario(editor):
        first, second = answer(editor.app, "first?"), answer(editor.app, "second?")
        merging = asyncio.Event()
        questions = editor.app.controller.side_questions
        questions.check_bridge = lambda thread, action="merge": first

        async def keep_thread(thread, action, instructions=""):
            await merging.wait()

        questions.keep_thread = keep_thread
        open_thread(editor.app.activity, first.thread)
        await editor.type("/merge")
        await editor.enter()
        assert editor.shown == first.thread and editor.draft == ""
        if elsewhere:
            open_thread(editor.app.activity, second.thread)
        await editor.type("next")
        merging.set()
        await editor.settled()
        assert editor.shown == (second.thread if elsewhere else None)
        assert editor.draft == "next"

    edit(scenario)


def test_an_unexpected_merge_failure_is_shown_and_keeps_the_thread(edit):
    errors = []

    async def scenario(editor):
        aside = answer(editor.app, "why?")
        questions = editor.app.controller.side_questions
        questions.check_bridge = lambda thread, action="merge": aside

        async def keep_thread(thread, action, instructions=""):
            raise RuntimeError("boom")

        questions.keep_thread = keep_thread
        editor.app.transcript.error = errors.append
        open_thread(editor.app.activity, aside.thread)
        await editor.type("/merge")
        await editor.enter()
        assert editor.shown == aside.thread
        assert editor.flashed == errors == ["/merge failed (RuntimeError)."]

    edit(scenario)


# --- The pop-up viewer, without a drawer ---


@pytest.mark.parametrize("typed", [True, False])
def test_the_viewer_opens_on_the_editor_only_when_asked_for(edit, monkeypatch, typed):
    opened = []

    class Browser:
        def __init__(self, asides, **options):
            opened.append((options["selected"], options["edit"]))

        async def run(self):
            assert viewer_open(app)
            # One that settles now is in the viewer already.
            app.aside_answered(answer(app, "later?"))

    monkeypatch.setattr("pcode.aside_ui.AsideBrowser", Browser)
    app = None

    async def scenario(editor):
        nonlocal app
        app = editor.app
        editor.drawer = None
        await editor.type("a draft")
        aside = answer(app, "why?")
        if typed:
            await editor.key(CTRL_Q)
        else:
            app.aside_answered(aside)
        await editor.until(lambda: bool(opened))
        await editor.settled()
        assert opened == [(aside.id, typed)] and editor.commands == ["/btw"]
        assert not viewer_open(app)
        assert editor.draft == "a draft" and not editor.prompted and not editor.asked

    edit(scenario)


@pytest.mark.parametrize("error", [PopupSuperseded, RuntimeError])
def test_a_viewer_that_could_not_open_is_not_left_open(monkeypatch, error):
    app = PreviewApp(console=Console(file=StringIO()))
    answer(app, "why?")
    app.prompt_session = SimpleNamespace(app=SimpleNamespace(style=None))
    monkeypatch.setattr(app.popups, "open", Mock(side_effect=error))
    if error is PopupSuperseded:
        assert asyncio.run(app.read_asides()) is None
    else:
        with pytest.raises(RuntimeError):
            asyncio.run(app.read_asides())
    assert not viewer_open(app)


# --- What else follows an answer ---


def test_the_viewer_is_queued_before_a_move_that_waits_for_the_session_to_be_idle(monkeypatch):
    app = PreviewApp(console=Console(file=StringIO()))
    done = []
    monkeypatch.setattr(app.controller, "command", lambda text, tag: done.append(text))
    monkeypatch.setattr(app.connection, "queue_idle_move", lambda: done.append("move"))
    aside = answer(app, "why?")
    app.aside_answered(aside)
    app.aside_changed(aside)
    assert done == ["/btw", "move", "move"]


def test_answers_read_in_the_drawer_are_told_to_a_host_only():
    app = PreviewApp(console=Console(file=StringIO()))
    side(app).asides_seen(["a"])  # This process's own records say so already.
    app.controller.asides_seen = seen = Mock()
    side(app).asides_seen(["a", "b"])
    seen.assert_called_once_with(["a", "b"])
    close(app.activity)
