"""Which process runs the session this terminal shows, and how that changes.

`SessionConnection` is held by the terminal (`PreviewApp`) as `connection`. It
owns the current controller, swaps it, moves a session running here into a host,
and knows whether the terminal is on its way out and what it leaves behind.
Which host to turn to, and starting one, is `pcode.session_hosts`; leaving for a
restart of the terminal app is `pcode.app_restart`. Both work through this.

Two promises hold through every change: nothing typed is lost or sent twice, and
a turn never runs in two processes, nor an interrupted one in none.

The state (`State`) is one value, and legal changes are few:

    CONNECTING  -> HOSTED                    the first host answered (or, failing, LOST)
    HERE        -> MOVING -> HANDED_OVER -> HOSTED      /detach; a failed move goes back
    HERE        -> HOSTED                    another session is shown instead
    HOSTED      -> REPLACING -> HOSTED       /restart; one refused changes nothing
    HOSTED      -> LOST -> HOSTED            the host went away; another is shown
    HOSTED      -> RECONNECTING -> HOSTED    the link to another machine dropped (or LOST)

Only the steps in between are stored (`_transit`), and LOST when no host ever
answered. HERE, HOSTED and a host's going away are read from the controller, which
already knows: stored beside it, they could disagree.
"""

from __future__ import annotations

import asyncio
import time
from collections.abc import AsyncIterator, Awaitable, Callable, Iterator
from contextlib import asynccontextmanager, contextmanager, suppress
from dataclasses import dataclass
from enum import Enum, auto
from typing import TYPE_CHECKING

from pcode.activity import BusySource
from pcode.controller import SessionController, runs_in_terminal
from pcode.error_report import error_message
from pcode.message_queue import (
    COMMAND_MODE,
    HANDOFF_TAG,
    starts_work,
    tell_dropped,
)
from pcode.remote import HostError, SessionUnreachable
from pcode.runtime import in_host

if TYPE_CHECKING:
    from pcode.controller import SessionView
    from pcode.popups import Popups
    from pcode.ui import Activity, Transcript

# Seconds between tries to reach a session on another machine; the last one repeats.
RECONNECT_DELAYS = (0.5, 2.0, 5.0, 10.0, 30.0)
# How long a host reached again may take to answer, its start included, before another try.
RECONNECT_ATTACH_SECONDS = 20.0
HOST_CANCEL_GRACE = 5.0
"""Seconds a host may stay busy after a cancel before Ctrl+D detaches rather than cancels again."""

NOTHING_TO_MOVE = (
    "Nothing to move to a background host yet: a session is saved with its "
    "first prompt. `pcode --host` starts one in a host."
)


class State(Enum):
    """Who runs the session this terminal shows."""

    # A host that has not answered yet; what is typed waits for it.
    CONNECTING = auto()
    # This process.
    HERE = auto()
    # Nobody: stopped here for a host to take over, its queue held.
    MOVING = auto()
    # A host has it, and this terminal still shows the session it let go of.
    HANDED_OVER = auto()
    # The host this terminal shows.
    HOSTED = auto()
    # That host is being replaced, so its going away is expected.
    REPLACING = auto()
    # The link to its machine dropped: the session may well run on, and is being reached again.
    RECONNECTING = auto()
    # Nobody this terminal can reach: its host went away, or never answered.
    LOST = auto()


class Exit(Enum):
    """Why this terminal is leaving, when that decides what becomes of its host.

    Any other way out (Ctrl+D, `/quit`) says nothing until the editor has
    exited, and then stops the host (`stop_host_on_exit`).
    """

    # SIGUSR2 asked: once the session is safe in a host (`pcode.app_restart`).
    APP_RESTART = auto()
    # The host is left running.
    DETACH = auto()
    # This terminal stopped the host, and tidies its worktree.
    STOP_HOST = auto()
    # A command this terminal sent ended the host's session (`/worktree finish`).
    ENDED = auto()


@dataclass(frozen=True)
class Previous:
    """Where `/attach -` goes."""

    # The host shown before the current one; None after leaving a session that
    # ran in this terminal.
    host: str | None = None
    # Its conversation, to resume should that host have stopped meanwhile (or,
    # after leaving one that ran here, always).
    session: str | None = None


@dataclass(frozen=True)
class TerminalActions:
    """What a change of process needs of the terminal showing the session."""

    # Handed to each controller, which draws the session on it.
    view: SessionView
    # Draws the session behind a controller just turned to, given its host's
    # welcome and a note on how it got here, and starts what follows.
    show: Callable[..., Awaitable[None]]
    redraw: Callable[[], None]
    # Has the running command await a step once its handler returns.
    run_next: Callable[..., None]
    sandbox_enabled: Callable[[], bool]
    # Starts looking at the other hosts, for the desktop notices.
    watch_hosts: Callable[[], None]
    # Puts text in the editor, unless something is typed there; whether it did.
    offer_draft: Callable[[str], bool]


class SessionConnection:
    """The controller of the session shown, and every change of who that is.

    `prompt` gives the editor's session, which starts after this does.
    """

    def __init__(
        self,
        transcript: Transcript,
        activity: Activity,
        popups: Popups,
        *,
        prompt: Callable[[], object],
        terminal: TerminalActions,
        runtime: object,
    ) -> None:
        self.transcript = transcript
        self.activity = activity
        self.popups = popups
        self.terminal = terminal
        self._prompt = prompt
        # The conversation itself, with the terminal as its view.
        self.controller = SessionController(terminal.view, activity, runtime)
        # The host a session here was handed to, until this terminal shows it.
        self._incoming = None
        # Any other step between two settled states, if one is under way (see `state`).
        self._transit: State | None = None
        self.exit: Exit | None = None
        # One change of process at a time, starting a host included. Not `/attach`'s
        # list: it is taken once something is picked.
        self.lock = asyncio.Lock()
        # The switch under way, while it can still be called off (`switching`).
        self._switch: asyncio.Timeout | None = None
        # Set once the session this terminal starts with is up (or failed to start).
        self.started = asyncio.Event()
        self.previous = Previous()
        # A session running here started another in the background: it moves
        # into a host once idle, so showing that one leaves this one running.
        self.move_when_idle = False
        # That move is queued as a `/detach` (HANDOFF_TAG), which then stays
        # quiet if the session got busy meanwhile. The queue generation it was
        # sent in: a Ctrl+C that drops it lets the next try queue another.
        self._move_queued: int | None = None
        # Queues a command (and its tag) the terminal runs itself, while the editor runs.
        self.run_in_terminal: Callable[[str, object], None] | None = None
        # Typed while no host can take it, for the one that will: (kind, text, mode or tag).
        self._waiting: list[tuple[str, str, object]] = []
        # Ctrl+C came while the host was being replaced: the next one is not to
        # carry on the turn, nor what was queued behind it.
        self._cancel_successor = False
        # The in-process controller's loops, by name, while this terminal runs them.
        self._loops: dict[str, asyncio.Task] = {}

    # What it is

    @property
    def remote_launch(self):
        """How the host shown was reached, when it runs on another machine."""
        return getattr(self.controller, "remote_launch", None)

    @property
    def runtime(self):
        return self.controller.runtime

    @property
    def hosted(self) -> bool:
        """Whether the session shown runs in a host (even one that has gone since)."""
        return in_host(self.runtime)

    @property
    def state(self) -> State:
        if self._incoming is not None:
            return State.HANDED_OVER
        if self._transit is not None:
            return self._transit
        if not self.hosted:
            return State.HERE
        return State.LOST if self.runtime.lost else State.HOSTED

    @property
    def host_has_session(self) -> bool:
        """Whether a host has the session, so the process exits as a hosted terminal does."""
        return self.hosted or self.state is State.HANDED_OVER

    @property
    def tidies_worktree(self) -> bool:
        """Whether the process exit asks about (and may remove) the session's worktree.

        A host left running, or gone by itself, keeps its own.
        """
        return not self.host_has_session or self.exit is Exit.STOP_HOST

    def active_session_id(self) -> str | None:
        if self.hosted:
            return self.runtime.session_id or None
        current = getattr(self.runtime, "session", None)
        return current.info.id if current else None

    def active_host_id(self) -> str | None:
        return (self.runtime.id or None) if self.hosted else None

    def host_unresponsive(self) -> bool:
        """Whether the host is still busy a while after this terminal's cancel.

        A hung host keeps its socket open, so it never counts as gone, and
        Ctrl+C or Ctrl+D would only send more cancels it ignores.
        """
        sent = getattr(self.controller, "cancel_sent", None) if self.hosted else None
        return sent is not None and time.monotonic() - sent >= HOST_CANCEL_GRACE

    # What the user sends

    def _hold_typed(self) -> bool:
        """Whether what is typed waits: nobody can take it now, and a host soon will."""
        # A host being replaced may have gathered up what its successor gets
        # already, so nothing more goes to it: this terminal could not tell.
        # Behind what already waits, so it keeps its place.
        waits = (State.CONNECTING, State.REPLACING, State.RECONNECTING)
        return self.state in waits or bool(self._waiting)

    def submit(self, text: str, mode: str) -> None:
        if self.state is State.LOST:
            self.not_sent([text])
        elif self._hold_typed():
            self._waiting.append(("submit", text, mode))
            self._show_waiting()
        else:
            self.controller.submit(text, mode)

    def command(self, text: str, tag: object) -> None:
        # A host's terminal runs its own commands itself, even before the
        # host answers; in-process they keep their place in the session's queue.
        hold = self._hold_typed()
        lost = self.state is State.LOST  # Nothing here takes commands off a queue either.
        if (self.hosted or hold or lost) and runs_in_terminal(text):
            self.run_in_terminal(text, tag)
        elif lost:
            self.not_sent([text])
        elif hold:
            self._waiting.append(("command", text, tag))
            self._show_waiting()
        else:
            self.controller.command(text, tag)

    def cancel(self) -> None:
        """Ctrl+C: stops the turn and drops what is queued, wherever each is by now.

        Before a first host answers, that is only what was typed ahead for it. While
        the session changes process, it is also the turn the next one is to
        continue: a session here notes that itself (`Turns.to_continue`).
        """
        if self.state in (State.REPLACING, State.RECONNECTING):
            self._cancel_successor = True
            if self.state is State.RECONNECTING:
                self.transcript.warning("The turn stops once the connection is back.")
            elif self.runtime.lost:
                self.transcript.warning("The turn stops once the new session host is up.")
        if self._incoming is not None:
            self._incoming.cancel()
        if self.state is not State.CONNECTING or not self._waiting:
            self.controller.cancel()
        if not self._waiting:
            return
        commands = [text for kind, text, _ in self._waiting if kind == "command"]
        prompts = len(self._waiting) - len(commands)
        self._waiting.clear()
        tell_dropped(commands, warning=self.transcript.warning, note=self.transcript.note)
        if prompts:
            self.transcript.flash(f"Cleared {prompts} queued message(s).")
        self._show_waiting()

    def _show_waiting(self) -> None:
        """Read as busy while what waits is work: as in-process, Ctrl+C then
        cancels it, not the draft."""
        work = any(kind == "submit" or starts_work(text) for kind, text, _ in self._waiting)
        self.activity.set_busy(BusySource.TYPED, work)

    @property
    def typed_ahead(self) -> bool:
        """Whether anything typed waits for a host to take it."""
        return bool(self._waiting)

    def _release_typed(self) -> None:
        """What waited goes to the session shown now, once, or is named if none can take it."""
        waiting, self._waiting = self._waiting, []
        if self.state is State.LOST:
            if waiting:
                self.not_sent([text for _, text, _ in waiting])
                self._show_waiting()
            return
        for kind, text, detail in waiting:
            if kind == "command":
                self.command(text, detail)
            else:
                self.submit(text, detail)
        self._show_waiting()

    def not_sent(self, texts: list[str], why: str = "no session is running to take it") -> None:
        """Name what was typed and will reach no model, so it can be sent again."""
        self.transcript.warning(f"Not sent, as {why}: " + " · ".join(texts))

    # The first host

    def expect_host(self) -> None:
        """The session is a host's that has yet to answer (or `not_attached`)."""
        self._transit = State.CONNECTING

    def not_attached(self) -> None:
        """It never answered: until another session is shown there is none."""
        self._transit = State.LOST
        self._release_typed()

    # Commands

    def check_leaving(self, command: str) -> None:
        """Refuse to show another session while leaving would stop this one's turn."""
        if self.hosted or self.state is State.CONNECTING:
            return
        if self.move_when_idle and not self._can_move_now():
            # Not just a turn: a side question would end here too.
            raise ValueError(
                "This session runs in this terminal until it is idle, then moves into a "
                f"background host so {command} leaves it running. Wait or cancel, then retry."
            )
        if not (self.activity.busy or self.activity.queued_prompts):
            return
        raise ValueError(
            "This session runs in this terminal, so leaving it stops its turn. "
            f"Wait or cancel, then {command}."
        )

    def stop_host(self, argument: str) -> None:
        """`/stop`."""
        if argument:
            raise ValueError("Usage: /stop")
        if not self.hosted:
            raise ValueError("/stop ends a session host; this session runs in this terminal.")
        if self.remote_launch is not None and self.runtime.lost:
            self.transcript.warning(
                "The session could not be told to stop: there is no connection to it."
            )
            self.exit = Exit.DETACH
            self.controller.running = False
            return
        # The worktree is left for this terminal to tidy once it exits, asking
        # the way a local session does; a host has nobody to ask.
        self.runtime.stop(keep_worktree=True)
        self.exit = Exit.STOP_HOST
        self.controller.running = False

    def detach(self, argument: str) -> None:
        """`/detach`: leave the host running, or move a session running here into one."""
        if argument:
            raise ValueError("Usage: /detach")
        if self.hosted:
            self.exit = Exit.DETACH
            self.controller.running = False
            return
        # Running here: move it into a host first, and stay on it.
        if not self.controller.model:
            raise ValueError("/detach needs a model; this is a local UI preview.")
        if getattr(self.runtime, "session", None) is None:
            raise ValueError(NOTHING_TO_MOVE)
        # Mid-turn too: the turn stops at its checkpoint and the host continues it.
        self.terminal.run_next(self.move_to_host)

    # Exiting

    def stop_host_on_exit(self) -> None:
        """Quitting (Ctrl+D, `/quit`) ends the host as `/stop` does, unless `/detach` asked.

        One starting its own successor is past stopping: that runs on.
        """
        if self._waiting:
            self.not_sent([text for _, text, _ in self._waiting], "this terminal is exiting")
            self._waiting.clear()
            self._show_waiting()
        if self.state is State.REPLACING:
            if self.exit is not Exit.STOP_HOST:  # Else stopped to be replaced from here.
                self.exit = Exit.DETACH
        elif self.state is State.RECONNECTING:
            self.exit = Exit.DETACH  # Out of reach, so it cannot be told to stop.
        elif self.hosted and self.exit in (None, Exit.APP_RESTART) and not self.runtime.lost:
            self.stop_host("")

    def left_behind(self) -> str:
        """After exiting from a host: what became of the session, and how to get back to it."""
        runtime = self.runtime
        launch = self.remote_launch
        if launch is not None and launch.come_back is not None:
            return self._left_behind_there(launch)
        resume = f"Continue with: pcode --continue {runtime.session_id}"
        if self.exit is Exit.STOP_HOST:
            return "Stopped the session host." + (f" {resume}" if runtime.session_id else "")
        if self.exit is Exit.ENDED:
            return resume if runtime.session_id else ""
        if self.state is State.REPLACING:
            # By the successor's ID, once the old host has said it; else the session's.
            successor = self.controller.successor
            how = f"--attach {successor or runtime.id}"
            if not successor and runtime.session_id:
                how = f"--continue {runtime.session_id}"
            line = (
                f"Session host {runtime.id} is restarting, and its session keeps running in "
                f"the background. Reattach: pcode {how}"
            )
            if self._cancel_successor:
                line += "\nIt may continue the turn you cancelled: Ctrl+C there stops it."
            return line
        if runtime.lost:
            return f"The session host {runtime.id} had exited."
        return (
            f"Session {runtime.id} keeps running in the background. "
            f"Reattach: pcode --attach {runtime.id}"
        )

    def _left_behind_there(self, launch) -> str:
        """`left_behind`, for a host on another machine."""
        session_id = self.runtime.session_id
        command = launch.come_back(session_id)
        if self.exit in (Exit.STOP_HOST, Exit.ENDED):
            return f"Stopped the session. Continue with: {command}" if session_id else ""
        if self.state is State.RECONNECTING:
            return f"The connection was lost. Come back to the session with: {command}"
        if self.runtime.lost:
            return f"Continue with: {command}" if session_id else ""
        return f"The session keeps running {launch.where}. Come back to it with: {command}"

    def session_ended(self) -> None:
        """The host: a command from this terminal ended the session, so the host is stopping."""
        if self.exit is not Exit.STOP_HOST:
            self.exit = Exit.ENDED
        self.controller.running = False
        session = self._prompt()
        app = session.app if session is not None else None
        # Not twice: `/stop` may already have asked it to exit.
        if app is not None and app.is_running and not (app.future is None or app.future.done()):
            app.exit()

    def host_closed(self) -> None:
        """The host this terminal was showing went away (stopped elsewhere, or crashed)."""
        if self.exit in (Exit.STOP_HOST, Exit.ENDED) or self.state is State.REPLACING:
            return  # Expected: this terminal is on its way out, or to the successor.
        runtime = self.runtime
        launch = self.remote_launch
        if (
            launch is not None
            and launch.reopen is not None
            and not self.controller.host_stopped
            and self.exit is None
        ):
            self._transit = State.RECONNECTING
            self.session_gone()
            self._prompt().app.create_background_task(self._reconnect(self.controller, launch))
            return
        successor = getattr(self.controller, "successor", None)
        if launch is not None and launch.come_back is not None:
            session = runtime.session_id
            how = f" {launch.come_back(session)} resumes it." if session else ""
            self.transcript.warning(f"The session host {launch.where} has stopped.{how}")
        elif successor:
            self.transcript.warning(
                f"The session host {runtime.id} is restarting on the current pcode as "
                f"{successor}: /attach {successor} shows it once it is up."
            )
        else:
            session = runtime.session_id and f" pcode --continue {runtime.session_id} resumes it."
            self.transcript.warning(
                f"The session host {runtime.id} has exited. /attach picks another;{session}"
            )
        self.session_gone()
        if self.activity.startup_label:
            self.activity.finish_startup(ok=False)
        self.terminal.redraw()

    async def _reconnect(self, lost, launch) -> None:
        """Reach the session behind `lost` again: only the link to its machine dropped.

        Until then what is typed waits for it. Showing another session meanwhile ends this.
        """
        session_id = lost.runtime.session_id
        self.transcript.warning(
            f"Lost the connection to the session {launch.where}. "
            "Reconnecting; what you send now waits for it."
        )
        if lost.unconfirmed:
            # Not sent again by itself: it may have arrived, and would then run twice.
            self.transcript.warning(
                "These may not have arrived; send them again if the session does not show "
                "them: " + " · ".join(lost.unconfirmed.values())
            )
        delays = iter(RECONNECT_DELAYS)
        delay = 0.0
        failure = None
        told: set[str] = set()
        try:
            with self.activity.waiting(f"Reconnecting to the session {launch.where}"):
                while failure is None:
                    delay = next(delays, delay)
                    await asyncio.sleep(delay)
                    if self.controller is not lost:
                        return
                    channel = None
                    try:
                        # The slow part, with the lock free for `/attach` and a restart.
                        again = await launch.reopen(session_id)
                        channel = await again.open_channel()
                        async with self.switching():
                            if self.controller is not lost:
                                return
                            async with asyncio.timeout(RECONNECT_ATTACH_SECONDS):
                                controller, welcome = await again.connect(
                                    self.terminal.view, self.activity, channel=channel
                                )
                            channel = None
                            # What waited was typed for this session, so it goes along.
                            self._transit = State.REPLACING
                            await self.adopt_controller(
                                controller, welcome, f"Reconnected to the session {launch.where}"
                            )
                            return
                    except SessionUnreachable as error:
                        failure = error_message(error)
                    except (HostError, OSError) as error:
                        # Still offline, or the machine is. Said once each: one that
                        # needs the user (an expired login) never passes by itself.
                        reason = (str(error).strip().splitlines() or [""])[-1][:300]
                        if reason and reason not in told:
                            told.add(reason)
                            self.transcript.note(f"Still reconnecting: {reason}")
                    finally:
                        if channel is not None:
                            channel[1].close()
        except Exception as error:
            failure = error_message(error, unexpected="Reconnecting failed")
        if self.controller is not lost:
            self.transcript.error(failure)
            return
        self._transit = None
        self._cancel_successor = False
        # Before a first prompt nothing was saved, and its host is gone.
        command = launch.come_back(session_id) if launch.come_back and session_id else ""
        self.transcript.warning(failure + (f" Come back to it with: {command}" if command else ""))
        self._release_typed()
        self.terminal.redraw()

    def session_gone(self) -> None:
        """The host shown has stopped: whatever it was last busy with, it no longer is."""
        self.activity.set_busy(BusySource.SESSION, False)
        self.activity.set_busy(BusySource.SENT, False)

    @contextmanager
    def replacing_host(self) -> Iterator[None]:
        """The host shown is being replaced, until its successor is shown or the body ends.

        No "has exited" warning when it goes, and what is typed then waits for
        the successor. That one comes up even if this terminal exits meanwhile,
        which cancels the body, so then the state stands to the end.
        """
        self._transit = State.REPLACING
        exiting = False
        try:
            yield
        except asyncio.CancelledError:
            exiting = True
            raise
        finally:
            if self._transit is State.REPLACING and not exiting:  # Not replaced.
                self._transit = None
                if self.runtime.lost:  # `host_closed` passed over it as expected.
                    self.session_gone()
                self._cancel_successor = False
                self._release_typed()

    # Moving a session that runs here into a host

    def _can_move_now(self) -> bool:
        """Whether this session, running here, can move into a host without stopping anything."""
        controller = self.controller
        return getattr(self.runtime, "session", None) is not None and not (
            self.activity.busy
            or self.activity.queued_prompts
            or controller.working()
            or controller.side_questions.asides.running
            or controller.side_questions.summarizing
        )

    def ask_to_move_when_idle(self) -> None:
        """A host now runs beside this session: have it move into one too, once it can."""
        # An unsaved session here has nothing to keep running.
        saved = getattr(self.runtime, "session", None)
        if not self.hosted and saved is not None and not self.move_when_idle:
            self.move_when_idle = True
            self.transcript.flash("This session keeps running in the background once it is idle.")
        self.queue_idle_move()

    def queue_idle_move(self) -> None:
        """Queue the move `move_when_idle` asked for, if nothing holds it back."""
        controller = self.controller
        if (
            self.move_when_idle
            and controller.running
            and not self.hosted
            # One at a time; one Ctrl+C dropped with the queue no longer counts.
            and self._move_queued != controller.queue.drops
            and self._can_move_now()
        ):
            self._move_queued = controller.queue.drops
            # Through the command queue, so it waits for any command running now.
            # The tag tells it from a `/detach` typed meanwhile (see run_command).
            controller.command("/detach", HANDOFF_TAG)

    def idle_move_due(self) -> None:
        """The queued move into a host: quietly not yet, if busy again since."""
        self._move_queued = None
        if self.move_when_idle and not self.hosted and self._can_move_now():
            self.terminal.run_next(self.move_to_host)
        # Otherwise the next turn's end (or side answer) tries again.

    async def move_to_host(self) -> None:
        """`/detach` in a session running here: carry it on in a new host, still shown here.

        The conversation, its worktree and its running jobs go to the host;
        only this terminal's own process stays behind. Mid-turn, the turn
        stops at its checkpoint and the host continues it ahead of anything
        queued (`settle_for_handoff`). Should the host fail to start, the
        session carries on here as if nothing happened.
        """
        async with self.lock:
            await self.move_under_lock()

    async def move_under_lock(self, *, resume_on_failure: bool = True) -> None:
        """`move_to_host`, for a caller holding `lock`. Without `resume_on_failure` a failed
        move leaves the session stopped (the app-restart signal is about to exit):
        nothing queued starts here, nor does the interrupted turn continue."""
        # One try: should it fail, the session carries on here as before.
        self.move_when_idle = False
        if self.state is not State.HERE or not isinstance(self.controller, SessionController):
            return  # Moved already (a `/detach` and the app-restart signal both asked).
        if getattr(self.runtime, "session", None) is None:
            raise ValueError(NOTHING_TO_MOVE)
        self._transit = State.MOVING
        try:
            await self.controller.settle_for_handoff()
            await self._hand_to_host()
        except BaseException:
            if self.state is State.MOVING:
                self._transit = None
                if resume_on_failure:
                    self.controller.resume_here()
            raise

    async def _hand_to_host(self) -> None:
        from filelock import Timeout

        from pcode.remote import HostError, spawn_host_async, wait_for_host
        from pcode.sessions import SessionError, is_open

        previous = self.controller
        runtime = previous.runtime
        saved = runtime.session
        jobs = getattr(runtime, "jobs", None)
        # Both before the host starts: it takes the session's lock, and adopts
        # jobs while it boots.
        # A title still being asked for would be written beside the host's own.
        stopped = previous.turns.to_continue
        await previous.names.stop_naming()
        released = jobs.release(saved.info.id) if jobs is not None else None
        saved.close()
        wait = self.activity.begin_wait("Moving this session to a background host")
        process = None
        # Else this process still holds it itself, and nobody took it meanwhile.
        let_go = not saved.lock.is_locked
        try:
            if is_open(saved.directory):
                raise SessionError("This session's lock could not be handed to a host.")
            identity, process, log = await spawn_host_async(
                model=previous.model,
                workspace=previous.workspace,
                resume=saved.info.id,
                session_dir=previous.session_dir,
                sandbox=self.terminal.sandbox_enabled(),
                # No `carry`: the host continues the turn only once this terminal
                # has it (`adopt_controller`), so a host that fails to come up and
                # is killed never runs it alongside `resume_here`.
            )
            controller, welcome = await wait_for_host(
                identity, self.terminal.view, self.activity, process, log
            )
            # From here the host owns the session: an exit before this terminal
            # shows it must leave its worktree to it.
            self._incoming = controller
        except BaseException as error:
            if process is not None and process.poll() is None:
                # Killed, never stopped: a stopped host tidies the worktree
                # this session is still working in.
                process.kill()
                await asyncio.to_thread(process.wait)
            try:
                saved.lock.acquire(timeout=0)
            except Timeout:
                if let_go:
                    self.transcript.warning(
                        "Another process opened this session meanwhile; turns here no "
                        "longer save safely. Quit, then `pcode --continue` it."
                    )
            if released is not None and not jobs.reclaim(released):
                # The killed host took them over first: its record is an orphan now.
                previous.adopt_jobs()
            if not isinstance(error, Exception):
                raise
            # Host errors carry the log tail and path; nothing secret.
            detail = str(error) if isinstance(error, (HostError, OSError)) else error_message(error)
            raise SessionError(
                f"Could not move this session to a background host, so it carries on here: {detail}"
            ) from error
        finally:
            self.activity.end_wait(wait)
        # At once, before anything below can fail or be cancelled (a quit
        # mid-move): the host owns the session now, and nothing else would
        # continue its turn or send what was typed for it. What the host shows
        # meanwhile waits for `controller.start`. Only commands this terminal
        # runs itself wait for the end: `/detach` or `/attach` means the session
        # in its host, which is not shown until then.
        interrupted = previous.turns.to_continue
        if interrupted:
            controller.continue_interrupted()
        commands: list[str] = []
        self._carry_typed(previous, controller, commands)
        where = (
            f"Moved mid-turn; continuing in the background host {identity}"
            if interrupted
            else f"Moved to the background host {identity}, its turn cancelled"
            if stopped
            else f"Moved to background session {identity}"
        )
        try:
            await self.adopt_controller(
                controller,
                welcome,
                f"{where}: /detach or closing the terminal now leaves it running",
                commands=commands,
            )
        finally:
            self._run_carried(commands)

    def _carry_typed(self, previous: SessionController, controller, commands: list[str]) -> None:
        """Send what was typed for `previous` on to the host it moved into, in order.

        Commands the terminal runs itself go in `commands`, for `_run_carried`.
        """
        for text, mode in previous.queue.take_typed():
            if controller.runtime.lost and not runs_in_terminal(text):
                # Gone again: released once that is shown, which names it.
                self._waiting.append(("submit", text, mode))
                self._show_waiting()
            elif mode != COMMAND_MODE:
                controller.submit(text, mode)
            elif runs_in_terminal(text):
                commands.append(text)
            else:
                controller.command(text, self.popups.stamp())

    def _run_carried(self, commands: list[str]) -> None:
        """Queue `commands` here, as a hosted terminal's always are, now the move is over.

        An app restart is about to exit, and would cancel them unrun: named
        instead, and after the replay, which would redraw that away.
        """
        if not commands:
            return
        if self.exit is Exit.APP_RESTART or self.run_in_terminal is None:
            self.transcript.warning(
                "Not run, as this terminal is exiting; run again in the new one if "
                "still wanted: " + ", ".join(commands)
            )
            return
        for text in commands:
            self.run_in_terminal(text, self.popups.stamp())

    # Turning to another controller

    @asynccontextmanager
    async def switching(self) -> AsyncIterator[None]:
        """Hold `lock` to show another session, which `call_off_switch` ends at once.

        Called off, the body stops where it waits and the session shown stays:
        an app restart moves that one, and would wait on this for nothing.
        """
        async with self.lock:
            try:
                async with asyncio.timeout(None) as switch:
                    self._switch = switch
                    try:
                        yield
                    finally:
                        self._switch = None
            except TimeoutError:
                if not switch.expired():
                    raise  # The body's own.

    def call_off_switch(self) -> None:
        if self._switch is not None and not self._switch.expired():
            self._switch.reschedule(asyncio.get_running_loop().time())

    async def commit_switch(self) -> None:
        """Past here the switch goes through: nothing calls it off half done."""
        switch, self._switch = self._switch, None
        if switch is None:
            return
        if switch.expired():
            await asyncio.sleep(0)  # Called off this instant: stops here.
        switch.reschedule(None)

    async def adopt_controller(
        self,
        controller,
        welcome: dict,
        note: str,
        *,
        preserve_welcome: bool = False,
        commands: list[str] | None = None,
    ) -> None:
        """Show the host behind `controller` in this terminal, leaving the current session.

        A session running in this process ends here (its journal keeps it for
        /resume or `pcode -c`); another host keeps running. One HANDED_OVER
        moved into that host, which has its turn and what was typed for it
        already (`_hand_to_host`); typed since goes there too, with commands
        for the terminal collected in `commands`.
        """
        commands = [] if commands is None else commands
        previous = self.controller
        handed_over = self.state is State.HANDED_OVER
        # Typed for the session being reached again, not for the one shown instead.
        astray = self.state is State.RECONNECTING
        if isinstance(previous, SessionController):
            # Handed over: the host now runs that same conversation.
            came_from = self.previous
            if not handed_over and (saved := getattr(previous.runtime, "session", None)):
                note += f" · left {saved.info.id} (/attach - resumes it)"
                # No host to come back to: `/attach -` resumes it in one.
                came_from = Previous(session=saved.info.id)
            elif not handed_over:
                # Nothing saved to come back to, and the session last started
                # in the background may be the one shown next.
                came_from = Previous()
            try:
                await self.leave_controller(previous)
                await self.commit_switch()
            except BaseException as error:
                if handed_over:
                    # Cancelled (a quit) or failed: the host has the session all the same.
                    self._carry_typed(previous, controller, commands)
                    previous.retire()
                    self.transcript.warning(
                        f"This session carries on in the background host {controller.id}; "
                        f"reattach with: pcode --attach {controller.id}"
                    )
                    # Leaving it running, once what was sent to it has gone out.
                    with suppress(Exception, asyncio.CancelledError):
                        await asyncio.wait_for(controller.detach(), 2.0)
                else:
                    controller.close()  # Never shown.
                if not handed_over and isinstance(error, Exception):
                    self.run_controller(previous)  # Still shown, so it goes on working.
                raise
            close = getattr(previous.runtime, "close", None)
            if close is not None:
                close()
            self.previous = came_from
            # No await from here to the swap, so nothing typed falls between.
            if handed_over:
                # Typed while it was let go: meant for the session, which runs there.
                self._carry_typed(previous, controller, commands)
            else:
                previous.clear_queue()  # Says what was dropped, as leaving it always has.
        else:
            await self.commit_switch()
            if not previous.runtime.lost:
                self.previous = Previous(previous.id, previous.runtime.session_id or None)
            previous.close()
        self.controller = controller
        self._transit = self._incoming = None
        if astray:
            self._cancel_successor = False
            if self._waiting:
                self.not_sent(
                    [text for _, text, _ in self._waiting], "another session is shown now"
                )
                self._waiting.clear()
                self._show_waiting()
        if controller.workspace is not None:
            from pcode.preferences import set_project_root
            from pcode.profiles import apply_profile_env

            set_project_root(controller.workspace)
            apply_profile_env(controller.workspace)
        if isinstance(previous, SessionController):
            # Only now, while the terminal reads `running` from the new one:
            # the loop running this command ends once it has finished.
            previous.retire()
        if self._cancel_successor:
            self._cancel_successor = False
            controller.cancel()  # Ahead of what was typed since.
        try:
            await self.terminal.show(controller, welcome, note, preserve_welcome=preserve_welcome)
        finally:
            controller.on_closed = self.host_closed
            if controller.runtime.lost:  # Already: nothing else would say so.
                self.host_closed()
            self._release_typed()

    def run_controller(self, controller: SessionController) -> None:
        """Start an in-process controller's loops, which this terminal owns.

        Or those that have ended, after leaving it failed half way.
        """
        app = self._prompt().app
        controller.closing = lambda: not app.is_running
        controller.interactive = True
        for name in ("watch_jobs", "watch_quota", "consume", "consume_commands"):
            loop = self._loops.get(name)
            if loop is None or loop.done() or loop.cancelling():
                self._loops[name] = app.create_background_task(getattr(controller, name)())

    async def leave_controller(self, controller, *, flush: bool = False) -> None:
        """Stop showing `controller`: detach from a host, or end an in-process session.

        `flush` (exiting) waits a moment for what was sent to a host to go out.
        """
        if self.hosted and controller is self.controller:
            # Leave before the loop shuts down, so the connection closing
            # reads as this terminal detaching, not the host dying.
            detach = getattr(controller, "detach", None)
            if not flush or detach is None:
                controller.close()
                return
            # And let what was sent go out (a move's continue and typed
            # messages, a stop) before an exit can cut it off.
            with suppress(TimeoutError):
                await asyncio.wait_for(detach(), 2.0)
            return
        if not isinstance(controller, SessionController):
            controller.close()
            return
        # In-process, the command leaving (/attach, /detach) runs in one of
        # these loops: awaiting itself would never end. adopt_controller stops it.
        loops = [task for task in self._loops.values() if task is not asyncio.current_task()]
        for task in loops:
            task.cancel()
        # Side questions outlive turns, not the terminal; nor does a title request.
        await controller.side_questions.asides.close()
        # Stopping them settled them: their journal entries go in before the session closes.
        await controller.side_questions.records_settled()
        await controller.names.stop_naming()
        for task in controller.tasks():
            if not task.done() and not task.cancelling():
                task.cancel()
        await asyncio.gather(*loops, *controller.tasks(), return_exceptions=True)
        if controller.extensions is not None:
            await controller.extensions.close()
            controller.extensions = None
