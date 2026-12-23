"""/btw threads in this terminal: which one the editor replies to, and when one opens.

`SideThreads` is held by the terminal (`PreviewApp`) as `side_threads`. Three
neighbours do the rest: `pcode.side_questions` asks the questions and keeps their
answers, wherever the session runs; `pcode.btw_view` finds and draws threads, and
keeps the drawer on the open one; `pcode.aside_ui` is the pop-up viewer, for a
terminal without a drawer.

The open thread is `Activity.btw_thread` and nothing here copies it. While it is
set, Enter replies to it (`submit`), so opening one hands it the draft in the
editor, and closing one hands the draft to the conversation. The draft itself is
never touched. That is fine when the reader did it, so an answer that opens by
itself checks first: not over a draft, nor over another thread.
"""

from __future__ import annotations

import asyncio
import time
from collections.abc import Callable
from typing import TYPE_CHECKING

from pcode.error_report import error_message
from pcode.popups import Popups, PopupSuperseded
from pcode.preferences import SETTINGS, load_preferences, overlay_popups
from pcode.shell_mode import shell_command

if TYPE_CHECKING:
    from pcode.aside import Aside
    from pcode.commands import CommandRegistry
    from pcode.session_connection import SessionConnection
    from pcode.ui import Activity, Transcript


class SideThreads:
    """Opens, closes and replies to side threads. `prompt` gives the editor's session,
    asked for each time as the editor starts after this does; `registry` is the
    editor's commands.
    """

    def __init__(
        self,
        transcript: Transcript,
        activity: Activity,
        popups: Popups,
        connection: SessionConnection,
        registry: CommandRegistry,
        *,
        prompt: Callable[[], object],
        redraw: Callable[[], None],
    ) -> None:
        self.transcript = transcript
        self.activity = activity
        self.popups = popups
        self.connection = connection
        self.registry = registry
        self._prompt = prompt
        self._redraw = redraw
        # The viewer follows answers that settle while it is open, so auto-open
        # has nothing to do then.
        self.viewer_open = False
        # `popup_view` as `drawer_host` last read it, and when.
        self._drawer_pref = False
        self._drawer_pref_at = float("-inf")
        # `/merge` and `/summarize` sent from a thread in the drawer, while they run.
        self._keeping: set[asyncio.Task] = set()
        # The stamp (`Popups.stamp`) an auto-open `/btw` was queued with. That viewer
        # opens on the answer, not the editor, since it can land mid-keystroke.
        # Matched by stamp rather than order: a queued command can be
        # dropped (Ctrl+C) or superseded without ever reaching `read`.
        # Counted too: a thread opened in the drawer shows no popup, so the
        # stamp stays put, and once its auto-opens are spent a `/btw`
        # typed with that same stamp is the reader's own.
        self._auto_open_stamp: int | None = None
        self._auto_opens_pending = 0

    @property
    def questions(self):
        """The session's side questions, in this process or its host."""
        return self.connection.controller.side_questions

    # --- An answer arriving ---

    def changed(self, aside: Aside) -> None:
        # The footer counts side questions, and an open viewer follows the
        # answer as it streams, so both only need to know that something moved.
        self._redraw()
        # A question that stopped may have been all that kept this session here.
        self.connection.queue_idle_move()

    def answered(self, aside: Aside) -> None:
        """Open a settled side answer when that is the preference."""
        # Queued as a command rather than opened here: the command consumer owns
        # the terminal, so the viewer waits for whatever popup or command is
        # already using it instead of racing it.
        if self.opens_by_itself():
            stamp = self.popups.stamp()
            if self._auto_open_stamp != stamp:
                self._auto_open_stamp = stamp
                self._auto_opens_pending = 0
            self._auto_opens_pending += 1
            self.connection.controller.command("/btw", stamp)
        self._redraw()
        # Queued behind the viewer: it moves once that closes.
        self.connection.queue_idle_move()

    def opens_by_itself(self) -> bool:
        """Whether a settled side answer should open the viewer by itself."""
        if self.viewer_open or self._reader_is_busy():
            return False
        default = SETTINGS["btw_auto_open"].default
        return load_preferences().get("btw_auto_open", default) == "on"

    def forget_auto_opens(self) -> None:
        """Ctrl+C dropped the queued commands, auto-open `/btw`s among them.

        Left counted, one would swallow the next `/btw` typed with the same stamp.
        """
        self._auto_opens_pending = 0

    def _take_auto_open(self) -> bool:
        """Whether the running `/btw` is one an answer queued; each counts once."""
        if self._auto_opens_pending <= 0:
            return False
        if not self.popups.running_command_sent_at(self._auto_open_stamp):
            return False
        self._auto_opens_pending -= 1
        return True

    def _reader_is_busy(self) -> bool:
        """Whether opening a thread now would change where the next Enter goes.

        A thread is open already, or there is a draft meant for the conversation,
        which Enter would then send to the thread instead.
        """
        from pcode.btw_view import current

        if current(self.activity):
            return True
        session = self._prompt()
        draft = session.default_buffer.text.strip() if session is not None else ""
        return bool(draft) and self.has_drawer()

    # --- Reading threads ---

    async def read(self, thread: str | None = None):
        """The side-answer viewer; returns a thread to bring into the conversation, if any.

        With a drawer (`has_drawer`) it opens the thread there, for the main
        editor to reply to, and returns at once: the view keeps a thread itself
        (`keep_thread`), so no command waits on it. Asked for with several
        threads, a bare `/btw` lets the reader pick which; a newly asked `/btw`
        passes `thread` and opens straight onto it. Ctrl+Q already goes straight
        back to the last one.
        """
        auto = thread is None and self._take_auto_open()
        if self.has_drawer():
            await self._read_in_drawer(thread, auto=auto)
            return None
        if thread is not None and self._prompt() is None:
            return None
        asides = self.questions.asides
        asked = asides.thread(thread) if thread is not None else None
        selected = asked[-1] if asked else asides.latest()
        _, request = await self._browse(
            ask=self.questions.follow_up,
            check_bridge=self.questions.check_bridge,
            selected=selected.id if selected is not None else None,
            edit=not auto,
        )
        return request

    async def _read_in_drawer(self, thread: str | None, *, auto: bool) -> None:
        if thread is None:
            asides = self.questions.asides
            latest = asides.latest()
            if latest is None:  # The command said so already.
                return
            # Queued when the answer arrived: since then the reader may have
            # opened a thread and be mid-reply, which this must not take over.
            if auto and self._reader_is_busy():
                return
            thread = latest.thread
            if not auto and len(asides.threads()) > 1:
                browser, _ = await self._browse(selected=latest.id, pick=True)
                thread = browser.picked if browser else None
                if thread is None:
                    return
        self._open(thread)
        self._redraw()

    async def _browse(self, **options):
        """Run the side-answer viewer: it and what it returned, or Nones if superseded."""
        from pcode.aside_ui import AsideBrowser

        session = self._prompt()
        self.viewer_open = True
        try:
            async with self.popups.open(title="Side threads") as surface:
                browser = AsideBrowser(
                    self.questions.asides,
                    stop=self.questions.cancel,
                    rich_theme=self.transcript.rich_theme,
                    code_theme=self.transcript.code_theme,
                    color_system=self.transcript.console.color_system,
                    input=surface.input,
                    output=surface.output,
                    style=session.app.style,
                    handoff=self.popups.appearance_paused,
                    **options,
                )
                return browser, await browser.run()
        except PopupSuperseded:
            return None, None
        finally:
            self.viewer_open = False

    # --- The drawer beside the terminal ---

    def has_drawer(self) -> bool:
        """Whether threads open in a drawer, where the main editor replies to them.

        Without one (`drawer_host`), the popup viewer shows them.
        """
        return self.transcript.console.is_terminal and self.drawer_host() is not None

    def drawer_host(self) -> str | None:
        """The session host a drawer beside the terminal reads threads from (`pcode.drawer`).

        Only for a terminal that answered the drawer probe, while `popup_view`
        is not `popup`, and a session host whose socket that terminal can find;
        else None. Asked every frame, so the setting is read again at most once
        a second.
        """
        from pcode import drawer, theme
        from pcode.host_protocol import host_dir

        if not theme.drawer_supported():
            return None
        now = time.monotonic()
        if now - self._drawer_pref_at > 1.0:
            self._drawer_pref_at = now
            self._drawer_pref = overlay_popups()
        runtime = getattr(self.connection.controller, "runtime", None)
        if not (self._drawer_pref and getattr(runtime, "remote", False)):
            return None
        if not drawer.reachable(host_dir()) or not drawer.valid_host(runtime.id):
            return None
        return runtime.id

    def seen(self, identities: list[str]) -> None:
        """The drawer showed these answers; a session host hears so (`asides_read`)."""
        seen = getattr(self.connection.controller, "asides_seen", None)
        if seen is not None:
            seen(identities)

    # --- The open thread, replied to from the editor ---

    def _open(self, thread: str) -> None:
        from pcode.btw_view import open_thread

        open_thread(self.activity, thread)

    def close(self) -> None:
        from pcode.btw_view import close

        close(self.activity)
        self._redraw()

    def toggle(self) -> None:
        """Ctrl+Q: toggle between the conversation and the thread last shown.

        Without a drawer it is a bare /btw: the viewer.
        """
        from pcode.btw_view import current, reopen_thread

        if current(self.activity):
            self.close()
        elif not self.has_drawer():
            self.connection.command("/btw", self.popups.stamp())
        elif (thread := reopen_thread(self.activity)) is None:
            self.transcript.flash("No side questions yet. Ask one with /btw QUESTION.")
        else:
            self._open(thread)

    def show_next(self) -> None:
        """Ctrl+\\: show the next older thread in place of this one, wrapping to the newest."""
        from pcode.btw_view import next_thread

        thread = next_thread(self.activity)
        if thread is None:
            self.transcript.flash("This is the only side thread.")
        else:
            self._open(thread)

    def submit(self, text: str) -> bool | None:
        """Send `text` to the open thread.

        None leaves it to the conversation: commands other than the thread's
        own, and anything typed while no thread is open. Those close the
        thread first, as their output goes to the conversation; /copy and
        /links read the thread, and /btw asks beside it, so they stay.
        True keeps the draft, refused with the reason shown.
        """
        from pcode.btw_view import current

        shown = current(self.activity)
        parts = text.split(maxsplit=1)
        if not shown or not parts:
            return None
        name = parts[0]
        argument = parts[1].strip() if len(parts) > 1 else ""
        if shell_command(text) is not None:
            # A `!command` runs in the shell, as ever.
            self.close()
            return None
        thread = shown[0].thread
        # `/etc/hosts …` is a path, so a question, as in the popup's editor.
        if not text.startswith("/") or "/" in name[1:]:
            return self._reply(thread, text)
        if name == "/close":
            self.close()
            return False
        if name == "/stop":
            if not self.questions.cancel() and not self.connection.hosted:
                self.transcript.flash("No side question is running.")
            return False
        if name in ("/merge", "/summarize"):
            return self._keep(name, thread, argument)
        if name not in ("/copy", "/links", "/btw", "/side"):
            # Unknown slash commands (like a mistyped /summarize) stay in the
            # thread with the draft intact instead of closing the drawer.
            if self.registry.find(name) is None:
                self.transcript.flash(f"Unknown command: {name}")
                return True
            self.close()
        return None

    def _reply(self, thread: str, text: str) -> bool:
        steers = self.questions.asides.running_in(thread) is not None
        try:
            self.questions.follow_up(thread, text)
        except ValueError as error:
            self.transcript.flash(str(error))
            return True
        if steers:
            self.transcript.flash("Steering the side answer.")
        return False

    def _keep(self, name: str, thread: str, instructions: str) -> bool:
        """`/merge` or `/summarize`: bring the thread into the conversation, then close it."""
        action = "merge" if name == "/merge" else "summary"
        try:
            self.questions.check_bridge(thread, action)
        except ValueError as error:
            self.transcript.flash(str(error))
            return True

        async def keep() -> None:
            try:
                await self.questions.keep_thread(thread, action, instructions)
            except ValueError as error:
                if self.activity.btw_thread is not None:
                    self.transcript.flash(str(error))
                self.transcript.warning(str(error))
                return
            except Exception as error:
                message = error_message(error, unexpected=f"{name} failed")
                if self.activity.btw_thread is not None:
                    self.transcript.flash(message)
                self.transcript.error(message)
                return
            # The reader may have gone to another thread meanwhile.
            if self.activity.btw_thread == thread:
                self.close()

        task = asyncio.create_task(keep())
        self._keeping.add(task)
        task.add_done_callback(self._keeping.discard)
        return False
