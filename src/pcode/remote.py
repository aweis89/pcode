"""The terminal's side of a session host (see `pcode.host`).

`RemoteController` stands in for `SessionController` while another process runs
the conversation. What the terminal asks for goes to the host as intents
(`submit`, `command`, `cancel`, ...) or queries; what the host shows arrives as
view calls, which `PreviewApp` renders exactly as it renders its own
controller's. The session's state (model, effort, commands, the live panel's
session fields, side questions) is mirrored from what the host sends.

`HostedSession` is the controller's `runtime` for the parts of the terminal that
read the conversation itself (`/tree`, `/tools`, `/diffs`, replay): it reads the
host's journal from disk, without owning it.
"""

import asyncio
import inspect
import json
import os
import re
import subprocess
import threading
import time
from collections.abc import Awaitable, Callable, Mapping
from contextlib import asynccontextmanager
from dataclasses import dataclass
from pathlib import Path

from pcode import spare_host
from pcode.activity import BusySource
from pcode.aside import Aside, Asides, apply_state
from pcode.commands import Command, CommandRegistry
from pcode.controller import SESSION_FIELDS, VIEW_CALLS, SessionController
from pcode.host_mirror import MIRROR_ENV, MirrorSink, mirror_root
from pcode.host_protocol import (
    LINE_LIMIT,
    PROTOCOL,
    HostEntry,
    dumps,
    host_dir,
    host_log_path,
    legacy_host_log_path,
    list_hosts,
    new_host_id,
    prune_host_logs,
    read_message,
    socket_path,
)
from pcode.jobs import Job, JobRegistry
from pcode.message_queue import starts_work
from pcode.model_completions import ModelCompletions
from pcode.remote_profile import RemoteProfile, scrubbed_env
from pcode.rpc import Peer, RemoteError, decode
from pcode.runtime import EditCompleted


class HostError(RuntimeError):
    """The host could not be reached, refused this terminal, or went away."""

    # Carries no provider text, so it is shown as is.
    sanitized = True


class SessionUnreachable(HostError):
    """Trying again will not bring this session back: its machine is stopped, say."""


class JobsView(JobRegistry):
    """The host's shell jobs, read from its registry directory for the jobs browser.

    Read only: nothing here launches, stops, or deletes a job (stopping is an
    intent sent to the host); `refresh` only reads what the host published.
    `home` is the host's registry directory, or the terminal's mirror of it
    (`pcode.host_mirror`).
    """

    def __init__(self, home: Path, *, mirrored: bool = False) -> None:
        super().__init__()
        self.home = home
        # A mirror keeps each job's files under `home/<job id>`; the host's own
        # registry names their real directories (an adopted job's is elsewhere).
        self.mirrored = mirrored

    def refresh(self) -> list:
        try:
            record = json.loads((self.home / "registry.json").read_text(encoding="utf-8"))
        except OSError, ValueError:
            record = {}
        entries = record.get("jobs") if isinstance(record, dict) else None
        for identity, entry in (entries if isinstance(entries, dict) else {}).items():
            if identity not in self.jobs and isinstance(entry, dict):
                try:
                    self.jobs[identity] = Job(
                        id=identity,
                        command=str(entry["command"]),
                        directory=self.home / identity
                        if self.mirrored
                        else Path(entry["directory"]),
                        supervisor_pid=int(entry["supervisor_pid"]),
                        started_at=float(entry["started_at"]),
                        background=True,
                        purpose=str(entry.get("purpose") or ""),
                    )
                except KeyError, TypeError, ValueError:
                    continue
        for job in self.jobs.values():
            if job.exit_code is not None:
                continue
            status = self._read_status(job)
            if status is None:
                continue
            job.pid = job.pid or status.get("pid")
            if status.get("exit_code") is not None:
                job.exit_code = status["exit_code"]
                job.ended_at = status.get("ended_at") or time.time()
        return []


class HostedSession:
    """The runtime a terminal attached to a host sees: the host's journal, read from disk.

    From the host's own files when it runs on this machine, or from the copy
    the host keeps sending (`mirror`) when the terminal cannot read its disk.
    """

    remote = True
    agent = None
    mcp = None
    recovery_blocked = None
    inspections = None

    def __init__(
        self, controller: "RemoteController", welcome: dict, mirror: MirrorSink | None = None
    ) -> None:
        self.controller = controller
        self.id = welcome["id"]
        self.pid = welcome["pid"]
        self.mirror = mirror
        self._directory = ""
        self.session = None
        self.session_id = ""
        self.jobs = None
        self.lost = False

    @property
    def tree(self):
        return self.session.tree if self.session is not None else None

    def follow(self, state: dict) -> None:
        """Keep up with the host: its journal (a new one after /new) and its jobs."""
        from pcode.sessions import SessionError, SessionJournal

        self.session_id = state.get("session_id", "")
        directory = state.get("session_directory", "")
        home = state.get("jobs_directory", "")
        if self.mirror is not None:
            directory = self.mirror.session_dir(directory)
            home = self.mirror.jobs_dir(home)
        self._directory = directory
        if not directory:
            self.session = None
        elif self.session is None or str(self.session.directory) != directory:
            try:
                self.session = SessionJournal.read(Path(directory))
            except OSError, SessionError, ValueError:
                self.session = None
        else:
            self.session.refresh()
        if not home:
            self.jobs = None
        elif self.jobs is None or str(self.jobs.home) != home:
            self.jobs = JobsView(Path(home), mirrored=self.mirror is not None)

    def refresh(self) -> None:
        from pcode.sessions import SessionError, SessionJournal

        if self.session is None and self._directory:
            # Named before its first file was written (or copied here).
            try:
                self.session = SessionJournal.read(Path(self._directory))
            except OSError, SessionError, ValueError:
                return
        if self.session is not None:
            try:
                self.session.refresh()
            except OSError, SessionError, ValueError:
                pass  # Keep what was read; the next refresh catches up.

    def stop(self, *, keep_worktree: bool = False) -> None:
        self.controller.peer.notify("stop", keep_worktree)

    def close(self) -> None:
        self.controller.close()


class _Calls:
    """What the host may call on this terminal: its view methods, and the mirrors."""

    def __init__(self, controller: "RemoteController") -> None:
        self._controller = controller
        # Calls that arrive before the welcome is applied wait for it.
        self._held: list | None = []

    def __getattr__(self, name: str):
        if name.startswith("_"):
            raise AttributeError(name)
        controller = self._controller

        def call(*args, **kwargs):
            if name == "mirror":
                # Applied as it comes, never held: the attach reply's journal
                # read needs the copy the host sent just before it.
                return controller.receive(name, args, kwargs)
            if self._held is not None:
                self._held.append((name, args, kwargs))
                return None
            return controller.receive(name, args, kwargs)

        return call


# Every attached controller's `Peer.serve()` task (and any fire-and-forget task
# waiting on its peer), held until it ends. The connection's protocol keeps its
# StreamReader only by weakref, so once a terminal drops a controller it has
# closed (`/switch`), the task, its peer and the reader are a cycle nothing else
# reaches until the closed writer's `connection_lost` ends `serve()`. A
# garbage collection in that gap destroys the task while it is pending, which
# asyncio reports to the loop's exception handler (prompt_toolkit's then opens a
# "Press ENTER" prompt that swallows the next line typed).
_serving: set[asyncio.Task] = set()


# The host's argument completers a terminal can run itself: each reads only the
# model catalog the host sends with its state, or the shared filesystem.
COMPLETERS = frozenset(
    {
        "aside_completions",
        "agents_completions",
        "model_list_completions",
        "model_command_completions",
        "chain_completions",
        "team_completions",
        "auto_completions",
        "accounts_completions",
        "login_completions",
        "advisor_completions",
        "path_completions",
    }
)


def _proxy(state: dict, controller: "RemoteController") -> Command:
    """A command the host runs, listed here for help and completion."""
    name = state["name"]
    # A host started before `completer` existed flags /btw with `models`.
    completer = state.get("completer") or ("aside_completions" if state.get("models") else None)

    arguments = tuple(state.get("arguments") or ())

    def refuse(argument: str) -> None:
        raise ValueError(f"{name} runs in the session host.")

    return Command(
        name,
        state["description"],
        refuse,
        arguments,
        tuple(state.get("aliases") or ()),
        free_arguments=bool(state.get("free_arguments")),
        # The host sends a list only for commands whose arguments change; the
        # rest (/worktree, /show-activity, ...) complete from their fixed list.
        argument_provider=lambda: tuple(controller.arguments.get(name, arguments)),
        group=state.get("group") or "Other",
        argument_descriptions=state.get("argument_descriptions") or None,
        argument_completer=controller.completer(completer) if completer in COMPLETERS else None,
    )


class RemoteSideQuestions:
    """The host's side questions, as an attached terminal asks for and shows them.

    Stands in for `pcode.side_questions.SideQuestions` on a `RemoteController`.
    """

    # A summary runs in the host, and a hosted session never hands off again.
    summarizing = False

    def __init__(self, controller: "RemoteController") -> None:
        self.controller = controller
        # Mirrors of the host's records.
        self.asides = Asides()
        # Whether the host can steer a running answer: older ones refuse it.
        self.steerable = False

    def cancel(self) -> None:
        # The answers run in the host; this terminal's records only mirror them.
        self.controller.peer.notify("cancel_asides")

    def check_bridge(self, thread: str, action: str = "merge"):
        """What the side-answer viewer checks before offering to merge; the host checks again."""
        activity = self.controller.activity
        if action == "merge" and (activity.busy or activity.queued):
            raise ValueError("Merging into the conversation waits for the running turn")
        return self.asides.follows(thread)

    def follow_up(self, thread: str, question: str) -> None:
        if not self.steerable or self.asides.running_in(thread) is None:
            self.asides.follows(thread)  # Refuses here what the host would refuse.

        async def ask() -> None:
            try:
                await self.controller.query("follow_up_aside", thread, question)
            except (ValueError, RemoteError) as error:
                self.controller.view.warning(f"{error}. Not sent: {question}")
            except ConnectionError:
                # Unretrieved, it would reach the loop's exception handler, whose
                # prompt_toolkit "Press ENTER" prompt swallows the next line typed.
                self.controller.view.warning(
                    f"The follow-up did not reach the session host. Not sent: {question}"
                )

        task = asyncio.create_task(ask())
        _serving.add(task)
        task.add_done_callback(_serving.discard)

    async def keep_thread(self, thread: str, action: str, instructions: str = "") -> None:
        await self.controller.query("keep_thread", thread, action, instructions)


class RemoteController:
    """A session host's controller, as seen from an attached terminal."""

    aside_completions = SessionController.aside_completions
    agents_completions = SessionController.agents_completions
    accounts_completions = SessionController.accounts_completions
    login_completions = SessionController.login_completions
    advisor_completions = SessionController.advisor_completions

    def completer(self, name: str):
        """One of COMPLETERS."""
        return getattr(self.model_completions, name, None) or getattr(self, name)

    def path_completions(self, argument: str):
        """An extension command's path argument, resolved against the host's workspace."""
        from pcode.path_completion import complete_paths

        return complete_paths(argument, self.workspace)

    def __init__(self, view, activity) -> None:
        self.view = view
        self.activity = activity
        self.peer: Peer | None = None
        self.runtime: HostedSession | None = None
        self.running = True
        self.registry = CommandRegistry()
        self.side_questions = RemoteSideQuestions(self)
        self.activity.asides = self.side_questions.asides.items
        self.arguments: dict[str, list[str]] = {}
        self.state: dict = {}
        self.model: str | None = None
        self.model_completions = ModelCompletions(self)
        self.rate_limit_fallback_from: str | None = None
        self.served_model: str | None = None
        self.team = None
        self.auto = None
        self.workspace = Path.cwd()
        self.session_dir: Path | None = None
        self.save_sessions = True
        self.resuming = False
        self.extensions = None
        self.skill_command_names: list[str] = []
        self._session_id = None
        self._saved_session = None
        self._needs_runtime = False
        self.startup_pending = False
        self.startup_error: Exception | None = None
        self.interactive = True
        self._calls = _Calls(self)
        self._serving: asyncio.Task | None = None
        self.on_closed = lambda: None
        # The host said it was stopping, rather than just going away.
        self.host_stopped = False
        # The host that carries the session on, when it stopped to restart.
        self.successor: str | None = None
        # When the oldest cancel that has not stopped the host's work went out.
        # Only `busy` going false clears it: a host can be stuck in a turn yet
        # still send job and state updates.
        self.cancel_sent: float | None = None
        # One per command sent and not yet answered by `after_command`, oldest
        # first: the host runs them in order and reports each exactly once.
        self._command_waits: list = []
        # The copy of the host's files, when this terminal cannot read its disk.
        self.mirror: MirrorSink | None = None
        # How this host was reached, when it is on another machine (`pcode.envs`).
        self.remote_launch: HostLaunch | None = None
        # Sent there and not confirmed yet: a link can take half a minute to read as
        # dropped, and what was written to it meanwhile is gone.
        self.unconfirmed: dict[int, str] = {}
        self._sent_count = 0
        self._confirming: set[asyncio.Task] = set()

    # Connecting

    @classmethod
    async def connect(cls, path: Path, view, activity) -> tuple["RemoteController", dict]:
        """Attach to the host at `path`; returns the controller and the host's welcome."""
        try:
            reader, writer = await asyncio.open_unix_connection(str(path), limit=LINE_LIMIT)
        except OSError as error:
            raise HostError(f"Cannot reach the session host at {path}: {error}") from error
        mirror = None
        if os.environ.get(MIRROR_ENV) == "1":
            # Tests, and checking the remote path on one machine.
            mirror = MirrorSink(mirror_root(path.stem))
        return await cls.attach_stream(reader, writer, view, activity, mirror=mirror, label=path)

    @classmethod
    async def attach_stream(
        cls,
        reader: asyncio.StreamReader,
        writer: asyncio.StreamWriter,
        view,
        activity,
        *,
        mirror: MirrorSink | None = None,
        label: object = "",
    ) -> tuple["RemoteController", dict]:
        """Attach over an open channel to a host (a socket, or a remote environment's bridge).

        With `mirror`, the host sends its journal and job state over the
        channel and they are read from the copy under `mirror.root`.
        """
        where = f" at {label}" if label else ""
        hello = {
            "type": "hello",
            "protocol": PROTOCOL,
            "prompt_source": True,
            "confirm_code": True,
        }
        if mirror is not None:
            hello["mirror"] = True
        try:
            writer.write(dumps(hello))
            await writer.drain()
            reply = await read_message(reader)
        except (OSError, ValueError) as error:
            writer.close()
            if mirror is not None:
                mirror.remove()
            raise HostError(f"The session host{where} did not answer: {error}") from error
        if reply is None or reply.get("type") != "ready":
            writer.close()
            if mirror is not None:
                mirror.remove()
            message = (reply or {}).get("message") or "The session host closed the connection."
            raise HostError(message)
        controller = cls(view, activity)
        controller.mirror = mirror
        controller.peer = Peer(reader, writer, controller._calls, allowed=VIEW_CALLS | {"mirror"})
        controller.peer.on_close = controller._closed
        controller._serving = asyncio.create_task(controller.peer.serve())
        _serving.add(controller._serving)
        controller._serving.add_done_callback(_serving.discard)
        try:
            try:
                welcome = await controller.peer.request("attach")
            except ConnectionError as error:
                raise HostError("The session host closed the connection.") from error
            controller.runtime = HostedSession(controller, welcome, mirror)
            controller.apply_state(welcome["session"])
            for name, value in welcome["activity"].items():
                controller.apply_field(name, value)
            for state in welcome["asides"]:
                controller.apply_aside(state)
        except BaseException:
            # Close the socket, or `_serving` pins this half-attached controller
            # (and the host keeps buffering view calls for it) until the host exits.
            controller.close()
            raise
        return controller, welcome

    async def start(self, welcome: dict) -> None:
        """Deliver the calls buffered in `welcome`, then whatever arrived since."""
        for name, args, kwargs in welcome["calls"]:
            await self._deliver(name, decode(args), decode(kwargs))
        while self._calls._held:
            name, args, kwargs = self._calls._held.pop(0)
            await self._deliver(name, args, kwargs)
        self._calls._held = None

    async def _deliver(self, name: str, args, kwargs) -> None:
        result = self.receive(name, args, kwargs)
        if inspect.isawaitable(result):
            await result

    @property
    def id(self) -> str:
        return self.runtime.id if self.runtime is not None else ""

    def close(self) -> None:
        """Detach: the host keeps running."""
        self.running = False
        self._end_command_waits()
        if self.peer is not None:
            self.peer.on_close = None
            self.peer.close()
        if self.mirror is not None:
            self.mirror.remove()

    async def detach(self) -> None:
        """`close`, then wait until what was sent has gone out."""
        self.close()
        if self._serving is not None:
            await asyncio.gather(self._serving, return_exceptions=True)

    def _end_command_waits(self) -> None:
        while self._command_waits:
            self.activity.end_wait(self._command_waits.pop())

    def _closed(self) -> None:
        self._end_command_waits()
        if self.runtime is not None:
            self.runtime.lost = True
        self.on_closed()

    # What the host sends

    def receive(self, name: str, args, kwargs):
        if name == "mirror":
            if self.mirror is not None and args and isinstance(args[0], dict):
                if not self.mirror.apply(args[0]) and self.peer is not None:
                    self.peer.notify("mirror_reset")
            return None
        if name == "state":
            for field, value in args[0].items():
                self.apply_field(field, value)
            self.view.redraw()
            return None
        if name == "session_state":
            self.apply_state(args[0])
            self.view.commands_changed()
            self.view.redraw()
            return None
        if name == "aside_changed":
            self.apply_aside(args[0])
            self.view.redraw()
            return None
        if name == "aside_answered":
            self.view.aside_answered(self.apply_aside(args[0]))
            return None
        if name == "host_closed":
            self.host_stopped = True
            self.successor = args[0] if args else None
            return None
        if name == "read_asides":
            return self._read_asides(*args)
        if name == "after_command" and self._command_waits:
            self.activity.end_wait(self._command_waits.pop(0))
        if self.runtime and (
            name in ("turn_ended", "replay_conversation", "show_branch")
            # The host journals an edit before sending it. /diffs reads the
            # running turn's edits from the journal, mid-turn too.
            or (name == "turn_event" and isinstance(args[0], EditCompleted))
        ):
            self.runtime.refresh()
        return getattr(self.view, name)(*args, **kwargs)

    def apply_field(self, name: str, value) -> None:
        if name not in SESSION_FIELDS:
            return
        if name == "busy":
            if not value:
                self.cancel_sent = None
            self.activity.set_busy(BusySource.SESSION, bool(value))
            self.activity.set_busy(BusySource.SENT, False)  # Answered for, whatever it was.
            return
        if name == "prompt_state" and value != getattr(self.activity, name):
            # Autohiding the task list is this terminal's preference, applied here.
            if value == "running":
                self.activity.tasks_autohidden = False
            elif self.activity.autohide_tasks:
                self.activity.tasks_autohidden = True
        setattr(self.activity, name, value)

    def apply_state(self, state: dict) -> None:
        self.state = state
        from pcode.auto_model import AutoPick
        from pcode.teams import Team

        self.model = state.get("model")
        self.rate_limit_fallback_from = state.get("rate_limit_fallback_from") or None
        self.served_model = state.get("served_model") or None
        self.team = Team.from_dict(state.get("team"))
        self.auto = AutoPick.from_dict(state.get("auto"))
        self.workspace = Path(state.get("workspace") or self.workspace)
        was_pending = self.startup_pending
        self.startup_pending = bool(state.get("startup_pending"))
        error = state.get("startup_error")
        self.startup_error = HostError(error) if error else None
        if was_pending and not self.startup_pending:
            self.activity.finish_startup(ok=self.startup_error is None)
        self.arguments = state.get("arguments") or {}
        self.skill_command_names = list(state.get("skills") or ())
        self.save_sessions = bool(state.get("saving"))
        directory = state.get("session_directory")
        self.session_dir = Path(directory).parent if directory else self.session_dir
        commands = state.get("commands") or []
        if [command.name for command in self.registry.commands] != [c["name"] for c in commands]:
            self.registry = CommandRegistry()
            for command in commands:
                self.registry.register(_proxy(command, self))
        self.registry.target_completer = self.aside_completions
        if self.runtime is not None:
            self.runtime.follow(state)

    def apply_aside(self, state: dict) -> Aside:
        aside = next(
            (item for item in self.side_questions.asides.items if item.id == state["id"]), None
        )
        new = aside is None
        if new:
            aside = Aside(question=state["question"], id=state["id"])
            self.side_questions.asides.items.append(aside)
        apply_state(aside, state)
        self.side_questions.steerable = "steers" in state
        if new:
            # The host dropped its oldest settled threads the same way.
            self.side_questions.asides._trim()
        return aside

    async def _read_asides(self, *args):
        """The viewer; then the host learns what was read, so no terminal shows it as ready.

        The host sends the `/btw` command's tag along and has finished that
        command by now (see `HostView.read_asides`), so the viewer runs as
        the command, which tells an auto-open and a superseded one apart.
        """
        tag = args[0] if args else None
        thread = args[1] if len(args) > 1 else None
        if args:
            self.view.command_started(tag)
        try:
            if thread is not None:
                return await self.view.read_asides(thread=thread)
            return await self.view.read_asides()
        finally:
            if args:
                self.view.command_finished()
            read = [aside.id for aside in self.side_questions.asides.items if aside.read]
            if read and self.peer is not None:
                self.peer.notify("asides_read", read)

    # What the terminal asks for

    def submit(self, text: str, mode: str) -> None:
        # Set now so Enter + Ctrl+C in one input batch cancels the pending
        # request rather than clearing the draft; the host's state follows.
        self.activity.set_busy(BusySource.SENT, True)
        self.peer.notify("submit", text, mode)
        self._confirm(text)

    def continue_interrupted(self) -> None:
        """Continue the turn this terminal stopped to move its session here (`/detach`)."""
        self.activity.set_busy(BusySource.SENT, True)
        self.peer.notify("continue_interrupted")

    def command(self, text: str, tag=None) -> None:
        if starts_work(text):
            self.activity.set_busy(BusySource.SENT, True)
        self._command_waits.append(self.activity.begin_wait(f"Running {text.split()[0]}"))
        self.peer.notify("command", text, tag)
        self._confirm(text)

    def _confirm(self, text: str) -> None:
        """Keep `text` in `unconfirmed` until a host on another machine has it."""
        if self.remote_launch is None or self.peer is None:
            return
        self._sent_count += 1
        number = self._sent_count
        self.unconfirmed[number] = text

        async def confirm() -> None:
            try:
                # Any request does: the host takes in what was sent before it first.
                await self.peer.request("peek")
            except ConnectionError:
                return
            except RemoteError:
                pass  # It answered, so it has what came before too.
            self.unconfirmed.pop(number, None)

        task = asyncio.create_task(confirm())
        self._confirming.add(task)
        task.add_done_callback(self._confirming.discard)

    def cancel(self) -> None:
        # The host drops queued commands, some without an `after_command`.
        self._end_command_waits()
        if self.cancel_sent is None:
            self.cancel_sent = time.monotonic()
        self.peer.notify("cancel")

    def set_thinking(self, mode: str) -> None:
        self.peer.notify("set_thinking", mode)

    def set_sandbox(self, enabled: bool) -> None:
        self.peer.notify("set_sandbox", enabled)

    def set_sandbox_default(self, enabled: bool) -> None:
        self.peer.notify("set_sandbox_default", enabled)

    def set_mcp_enabled(self, name: str, enabled: bool) -> None:
        self.peer.notify("set_mcp_enabled", name, enabled)

    def set_mcp_default(self, name: str, enabled: bool) -> None:
        self.peer.notify("set_mcp_default", name, enabled)

    def mcp_logout(self, name: str) -> None:
        self.peer.notify("mcp_logout", name)

    def enable_all_mcp(self) -> None:
        self.peer.notify("enable_all_mcp")

    def cancel_mcp(self) -> None:
        self.peer.notify("cancel_mcp")

    def adjust_effort(self, direction: int) -> None:
        self.peer.notify("adjust_effort", direction)

    def stop_jobs(self, job_ids) -> None:
        self.peer.notify("stop_jobs", job_ids)

    def asides_seen(self, identities: list[str]) -> None:
        """Answers this terminal showed outside the viewer, read as `_read_asides` reports."""
        if self.peer is not None:
            self.peer.notify("asides_read", identities)

    def watch_job(self, job_id) -> None:
        self.peer.notify("watch_job", job_id)

    def bind_task(self, task_id: str) -> None:
        self.peer.notify("bind_task", task_id)

    async def query(self, name: str, *args):
        with self.activity.waiting("Waiting for the session host"):
            return await self.peer.request("query", name, *args)

    def reasoning_deadline(self) -> str:
        return self.state.get("reasoning_deadline", "")

    def current_effort(self) -> str:
        return self.state.get("effort", "n/a") if self.model else "n/a"

    def context_label(self) -> str:
        return self.state.get("context", "")

    def image_input(self) -> bool | None:
        return self.state.get("image_input")

    def session_title(self) -> str:
        return self.state.get("session_title") or ""

    def capability_tips(self) -> list[str]:
        return self.state.get("tips") or []

    def auto_choice(self) -> dict[str, str] | None:
        return self.state.get("auto_choice") or None

    def model_suggestions(self) -> list[str]:
        return self.state.get("models") or []

    async def navigate_tree(self, identity: str | None, *, edit: bool = False) -> str:
        return await self.query("navigate_tree", identity, edit)


@dataclass
class HostLaunch:
    """A host to connect to once the terminal's event loop runs: just spawned, or running."""

    id: str
    process: subprocess.Popen | None = None
    log: Path | None = None
    directory: Path | None = None
    # Set when `--continue` routed to an existing host: if it vanishes before
    # we attach (idle-stop, or an older app quitting), we can spawn a fresh one.
    resume: str | None = None
    # Existing host's PID when attaching, so respawn waits for it to release `.lock`.
    pid: int | None = None
    # A host whose socket this machine cannot reach (`pcode.envs`): opens the
    # channel to it, and the terminal reads its journal from a mirror.
    opener: Callable[[], Awaitable[tuple[asyncio.StreamReader, asyncio.StreamWriter]]] | None = None
    # Where the host runs, for messages ("in gce-dev").
    where: str = ""
    # Given the session's id ("" before its first prompt): how to reach it again once the
    # channel dropped, in the same host or a new one. Raises `HostError` to be asked again
    # later, `SessionUnreachable` to give up.
    reopen: Callable[[str], Awaitable["HostLaunch"]] | None = None
    # The command that comes back to it from a shell, given the session's id.
    come_back: Callable[[str], str] | None = None

    async def open_channel(self) -> tuple[asyncio.StreamReader, asyncio.StreamWriter]:
        """The channel to a host on another machine, for `connect`."""
        try:
            return await self.opener()
        except OSError as error:
            raise HostError(f"Cannot reach the session host {self.where}: {error}") from error

    async def connect(self, view, activity, *, channel=None) -> tuple[RemoteController, dict]:
        if self.opener is not None:
            reader, writer = channel or await self.open_channel()
            mirror = MirrorSink(mirror_root(self.id))
            controller, welcome = await RemoteController.attach_stream(
                reader, writer, view, activity, mirror=mirror, label=self.where or self.id
            )
            controller.remote_launch = self
            return controller, welcome
        return await wait_for_host(
            self.id, view, activity, self.process, self.log, directory=self.directory
        )

    @classmethod
    def running(cls, entry: HostEntry, *, resume: str | None = None) -> "HostLaunch":
        return cls(
            entry.id,
            log=Path(entry.log) if entry.log else None,
            resume=resume,
            pid=entry.pid or None,
        )


# The id Pcode.app picks for the host a pane starts (`app_host_id`).
APP_HOST_ID_ENV = "PCODE_HOST_ID"
# Pcode.app sets this for the process that starts the pane's host. The host's
# shell commands and sub-agents must not inherit it.
TERMINAL_ONLY_ENV = frozenset({APP_HOST_ID_ENV})


def workspace_env(
    workspace: Path, environ: Mapping[str, str] | None = None, *, timeout: float = 30.0
) -> tuple[dict[str, str] | None, str]:
    """The environment a terminal opened in `workspace` would have, and why not if not.

    A host inherits the environment of whatever spawns it. Started from
    another project's session (Conductor's `start_session`, an auto-resume),
    that is the other project's direnv: its tokens and keys, not this
    workspace's, so a provider key exported by this project's `.envrc` is
    missing and the host fails to start. `direnv exec` unloads the caller's
    direnv and loads the workspace's, as `pcode.launch` does for a terminal.

    `(None, "")` means inherit as before with nothing to report: direnv is
    absent, or no `.envrc` applies and none is loaded. `(None, reason)`
    means direnv should have loaded one and could not (an `.envrc` not yet
    allowed, a load that timed out); the reason carries the exit status
    only, never direnv's output, which an `.envrc` can fill with values.
    """
    import shutil

    from pcode.launch import direnv_applies

    environ = os.environ if environ is None else environ
    direnv = shutil.which("direnv", path=environ.get("PATH"))
    if direnv is None or not direnv_applies(workspace, environ):
        return None, ""
    try:
        result = subprocess.run(
            [direnv, "exec", str(workspace), "/usr/bin/env", "-0"],
            env=dict(environ),
            cwd=workspace,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            timeout=timeout,
            check=False,
        )
    except subprocess.TimeoutExpired:
        return None, f"`direnv exec {workspace}` took over {timeout:g}s"
    except OSError as error:
        return None, f"`direnv exec {workspace}` could not run ({type(error).__name__})"
    if result.returncode != 0:
        return None, (
            f"`direnv exec {workspace}` exited {result.returncode}; "
            f"is its .envrc allowed (`direnv allow {workspace}`)?"
        )
    pairs = (item.partition(b"=") for item in result.stdout.split(b"\0") if b"=" in item)
    env = {key.decode(errors="replace"): value.decode(errors="replace") for key, _, value in pairs}
    return env, ""


def app_host_id(directory: Path | None = None) -> str | None:
    """The host id Pcode.app chose for this pane, consumed so only the first host uses it.

    The app stops a closed pane's host by this id, which it knows before the
    host has booted and reported one. Ignored when malformed or already taken
    (a host from before a restart still holds it).
    """
    value = os.environ.pop(APP_HOST_ID_ENV, "")
    if not re.fullmatch(r"[0-9a-f]{8}", value):
        return None
    if (
        socket_path(value, directory).exists()
        or (directory or host_dir()).joinpath(f"{value}.json").exists()
    ):
        return None
    return value


def spawn_host(
    *,
    model: str | None = None,
    effort: str | None = None,
    workspace: Path,
    resume: str | None = None,
    session_dir: Path | None = None,
    no_save: bool = False,
    worktree=None,
    no_worktree: bool = False,
    sandbox: bool | None = None,
    comparison: str | None = None,
    fork: bool = False,
    fork_turn: str | None = None,
    fork_keep_turn: bool = False,
    task_id: str | None = None,
    directory: Path | None = None,
    profile: RemoteProfile | None = None,
    identity: str | None = None,
    carry: dict | None = None,
    conductor: bool = False,
    conductor_profile: str | None = None,
    env: Mapping[str, str] | None = None,
) -> tuple[str, subprocess.Popen | spare_host.AdoptedProcess, Path]:
    """Start a host from this process, so it inherits this terminal's environment.

    With a remote `profile` it inherits only the allowlisted part of it, always
    works in a fresh worktree, and runs under the profile's limits. `carry` is
    what the process it replaces mid-turn hands over (`SessionHost.take_over`):
    `{"continue": bool, "messages": [[text, mode], ...]}`, passed in a private
    file rather than on its command line, where `ps` would show the messages.

    Without a profile, the waiting spare host (`pcode.spare_host`) forks the
    session's host when it can, saving it the imports; a spare starts in the
    background if none is waiting.
    """
    directory = directory or host_dir()
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    identity = identity or new_host_id()
    socket_path(identity, directory)  # Fail here, not in the child, on a too-long path.
    prune_host_logs(directory)
    log = host_log_path(identity, directory)
    log.parent.mkdir(mode=0o700, exist_ok=True)
    argv = [
        *spare_host.HOST_COMMAND,
        "--id",
        identity,
        "--model",
        model or "",
        "--workspace",
        str(workspace),
    ]
    if effort:
        argv += ["--effort", effort]
    handover = None
    if carry:
        handover = write_carry(carry, identity, directory)
        argv += ["--carry", str(handover)]
    if resume:
        argv += ["--resume", resume]
        if fork:
            argv.append("--fork")
            if fork_turn:
                argv += ["--fork-turn", fork_turn]
            if fork_keep_turn:
                argv.append("--fork-keep-turn")
    if session_dir:
        argv += ["--session-dir", str(session_dir)]
    if no_save:
        argv.append("--no-save")
    if task_id:
        argv += ["--task", task_id]
    if profile is not None:
        # The profile always makes a worktree; only its name may be chosen.
        argv += ["--remote-profile", profile.to_json()]
        if isinstance(worktree, str):
            argv += ["--worktree", worktree]
    elif no_worktree:
        argv.append("--no-worktree")
    elif isinstance(worktree, str):
        argv += ["--worktree", worktree]
    elif worktree:
        argv.append("--worktree")
    if profile is None and sandbox is not None:
        argv.append("--sandbox" if sandbox else "--no-sandbox")
    if comparison:
        argv += ["--comparison", comparison]
    if conductor:
        argv.append("--conductor")
        if conductor_profile:
            argv += ["--conductor-profile", conductor_profile]
    base_env = os.environ if env is None else env
    inherited = base_env if profile is None else scrubbed_env(base_env)
    child_env = {
        **{key: value for key, value in inherited.items() if key not in TERMINAL_ONLY_ENV},
        "PCODE_HOST_LOG": str(log),
        "PCODE_HOST_DIR": str(directory),
    }
    if profile is None:
        host_argv = argv[len(spare_host.HOST_COMMAND) :]
        adopted = spare_host.claim(host_argv, child_env, workspace, log, directory)
        spare_host.start(directory)
        if adopted is not None:
            return identity, adopted, log
    try:
        fd = os.open(log, os.O_CREAT | os.O_APPEND | os.O_WRONLY, 0o600)
        with os.fdopen(fd, "ab") as output:
            process = subprocess.Popen(
                argv,
                stdin=subprocess.DEVNULL,
                stdout=output,
                stderr=output,
                cwd=workspace,
                env=child_env,
                # Its own session: closing this terminal's tab does not signal it.
                start_new_session=True,
            )
    except BaseException:
        if handover is not None:
            handover.unlink(missing_ok=True)  # No host will ever read it.
        raise
    return identity, process, log


async def spawn_host_async(**options) -> tuple[str, subprocess.Popen, Path]:
    """`spawn_host` off the event loop. Cancelled, it leaves no host behind.

    Nothing stops a thread half way, and only it learns of a host it starts
    after its caller has gone: it kills that one itself.
    """
    handing_over = threading.Lock()
    cancelled = False
    spawned = None

    def spawn():
        nonlocal spawned
        started = spawn_host(**options)
        with handing_over:
            if not cancelled:
                spawned = started
                return started
        started[1].kill()
        started[1].wait()
        return started

    try:
        return await asyncio.to_thread(spawn)
    except asyncio.CancelledError:
        with handing_over:
            cancelled = True
        if spawned is not None:  # Just now, with nobody left to give it to.
            spawned[1].kill()
            await asyncio.to_thread(spawned[1].wait)
        raise


def write_carry(carry: dict, identity: str, directory: Path) -> Path:
    """Write the hand-over `--carry` names for host `identity`, readable by this user alone."""
    # Not `.json`: `list_hosts` reads every one of those as a host's entry.
    handover = directory / f"{identity}.carry"
    fd = os.open(handover, os.O_CREAT | os.O_TRUNC | os.O_WRONLY, 0o600)
    with os.fdopen(fd, "w") as file:
        json.dump(carry, file)
    return handover


def undelivered(identity: str, directory: Path) -> str:
    """What host `identity`'s unread hand-over held, removing it: a sentence, or "".

    For a successor that never started, so the messages its predecessor
    queued are at least shown to whoever asked for the restart.
    """
    path = directory / f"{identity}.carry"
    try:
        carry = json.loads(path.read_text())
    except OSError, ValueError:
        return ""
    finally:
        path.unlink(missing_ok=True)
    if not isinstance(carry, dict):
        return ""
    parts = []
    if carry.get("continue"):
        parts.append("its interrupted turn (pcode --continue it, then /continue)")
    texts = [message[0] for message in carry.get("messages") or () if message]
    texts += carry.get("commands") or []
    if texts:
        parts.append("what was queued: " + " · ".join(texts))
    return " Not carried on: " + "; ".join(parts) + "." if parts else ""


async def wait_for_host(
    identity: str,
    view,
    activity,
    process: subprocess.Popen | None = None,
    log: Path | None = None,
    *,
    directory: Path | None = None,
    timeout: float = 300.0,
) -> tuple[RemoteController, dict]:
    """Connect once the host is listening. Worktree setup can make that a while."""
    path = socket_path(identity, directory)
    deadline = time.monotonic() + timeout
    while True:
        if process is not None and process.poll() is not None:
            raise HostError(exit_message(process, log))
        if process is None and not path.exists() and not path.with_suffix(".json").exists():
            # Neither socket nor entry: it stopped (both go together), as
            # opposed to starting up, which writes the entry long before the socket.
            raise HostError(f"Session host {identity} is no longer running.")
        if path.exists():
            try:
                return await RemoteController.connect(path, view, activity)
            except HostError:
                if process is None:
                    raise
        if time.monotonic() > deadline:
            raise HostError(f"The session host did not start within {timeout:.0f}s; see {log}.")
        await asyncio.sleep(0.05)


def exit_message(process, log: Path | None) -> str:
    """Why a host `spawn_host` started is not running: its status, when known, and its log."""
    tail = ""
    if log is not None:
        try:
            lines = log.read_text(errors="replace").strip().splitlines()
            tail = "\n".join(lines[-8:])
        except OSError:
            pass
    message = "The session host exited during startup"
    # A host forked from a spare that has gone too has no status anyone can read.
    if getattr(process, "status_known", True):
        message += f" (status {process.returncode})"
    message += "."
    if tail:
        message += f"\n{tail}"
    if log is not None:
        message += f"\nLog: {log}"
    return message


def others(current: str | None, directory: Path | None = None) -> list[HostEntry]:
    return [entry for entry in list_hosts(directory) if entry.id != current]


def _running(pid: int) -> bool:
    # A host this terminal spawned is its child: until reaped it lingers as a
    # zombie that still answers kill(pid, 0), so a wait would run to its timeout.
    try:
        reaped, _ = os.waitpid(pid, os.WNOHANG)
    except ChildProcessError:
        pass  # Not our child (attached to a running host): kill() tells.
    else:
        if reaped:
            return False
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


async def wait_for_exit(pid: int, timeout: float = 30.0) -> bool:
    """Until the host has let go of its session: the next host can then open it.

    False if it was still running when `timeout` ran out.
    """
    deadline = time.monotonic() + timeout
    while _running(pid) and time.monotonic() < deadline:
        await asyncio.sleep(0.05)
    return not _running(pid)


def wait_for_exit_sync(pid: int, timeout: float = 30.0) -> None:
    deadline = time.monotonic() + timeout
    while _running(pid) and time.monotonic() < deadline:
        time.sleep(0.05)


async def stop_entry(entry: HostEntry, *, keep_worktree: bool = False) -> bool:
    """Stop another host without attaching to it; False if it has not exited yet."""
    await notify_host(entry, "stop", keep_worktree)
    return await wait_for_exit(entry.pid)


async def stop_if_idle(
    entry: HostEntry, *, require_detached: bool = False, keep_worktree: bool = False
) -> str:
    """Stop a host as it would stop itself once idle; else return why not.

    When `require_detached` is True, attached human terminals also refuse the stop
    atomically on the host. When `keep_worktree` is True, the session's worktree
    is left untouched. Returns "" once it has exited, else what it is busy with.
    """
    args = (require_detached, keep_worktree) if (require_detached or keep_worktree) else ()
    try:
        reason = await request_host(entry, "stop_if_idle", *args)
    except RemoteError as error:
        if args and error.type_name == "TypeError":
            # Host supports an older stop_if_idle signature: check entry best-effort.
            if require_detached and entry.attached > 0:
                return f"{entry.attached} terminal(s) attached"
            reason = await request_host(entry, "stop_if_idle")
        elif error.type_name == "PermissionError":
            # A host older than the call can only be judged by its entry, and is
            # stopped leaving its worktree alone: nobody chose to finish it.
            if require_detached and entry.attached > 0:
                return f"{entry.attached} terminal(s) attached"
            if entry.state != "idle":
                return "a turn is running"
            await notify_host(entry, "stop", True)
            reason = ""
        else:
            raise
    if reason:
        return reason
    if not await wait_for_exit(entry.pid):
        raise HostError("it was told to stop but is still running after 30 s")
    return ""


TOO_OLD_TO_RESTART = "it predates restarting from elsewhere; /restart it in its own terminal"
# How long a host restarting mid-turn may take to let go: it finishes compaction first.
INTERRUPT_TIMEOUT = 300.0


async def restart_entry(
    entry: HostEntry,
    directory: Path | None = None,
    *,
    timeout: float | None = None,
    interrupt: bool = False,
) -> tuple[str, str]:
    """Restart another host on the pcode installed now: (successor's ID, "") or ("", why not).

    The host starts its successor itself, so the successor keeps that host's
    environment, not this caller's (another project's credentials, say). A
    host older than the call is skipped rather than restarted from here. Returns
    once the successor has written its entry, so it can be attached to.
    `interrupt` restarts a busy host as well, continuing its turn in the
    successor; a host older than that is asked plainly, and skipped if busy.
    """
    if timeout is None:
        timeout = INTERRUPT_TIMEOUT if interrupt else 30.0
    try:
        try:
            answer = await request_host(entry, "restart", *((True,) if interrupt else ()))
        except RemoteError as error:
            if not (interrupt and error.type_name == "TypeError"):
                raise
            answer = await request_host(entry, "restart")
    except RemoteError as error:
        if error.type_name != "PermissionError":
            raise
        return "", TOO_OLD_TO_RESTART
    if skipped := answer.get("skipped"):
        return "", skipped
    if not await wait_for_exit(entry.pid, timeout):
        raise HostError(f"it was told to restart but is still running after {timeout:g} s")
    successor = answer["id"]
    directory = directory or host_dir()
    # Spawning creates the log, before the old host exits; a host still running
    # older code writes its successor's log beside the status files.
    # Legacy first: a prune elsewhere only ever moves a log from there into `logs/`.
    log = legacy_host_log_path(successor, directory)
    if not log.exists():
        log = host_log_path(successor, directory)
    if not log.exists():
        raise HostError(
            f"it stopped but could not start its successor; see {entry.log}."
            + undelivered(successor, directory)
        )
    # Written first thing once its code has loaded: the new code imports cleanly.
    deadline = time.monotonic() + timeout
    while not socket_path(successor, directory).with_suffix(".json").exists():
        if time.monotonic() > deadline:
            raise HostError(
                f"its successor {successor} did not start; see {log}."
                + undelivered(successor, directory)
            )
        await asyncio.sleep(0.05)
    return successor, ""


async def restart_and_report(entry: HostEntry, *, interrupt: bool = False) -> tuple[str, bool]:
    """`restart_entry` as one line to show, and whether it is an error."""
    try:
        successor, skipped = await (
            restart_entry(entry, interrupt=True) if interrupt else restart_entry(entry)
        )
    except (OSError, ValueError, HostError, RemoteError) as error:
        # Usually gone since it was listed (stopped itself, or crashed).
        return f"Could not restart {entry.id}: {error}", True
    if skipped:
        return f"Skipped {entry.id}  {entry.label()}: {skipped}", False
    return f"Restarted {entry.id} as {successor}  {entry.label()}", False


@asynccontextmanager
async def _host_peer(entry: HostEntry, timeout: float = 5.0, *, hold: bool = False):
    """A connection to a host for one call, not an attached terminal.

    With `hold` it is there to keep the host running, so Pcode.app does not
    hibernate the session meanwhile.
    """

    async def hello():
        reader, writer = await asyncio.open_unix_connection(str(entry.socket), limit=LINE_LIMIT)
        try:
            writer.write(
                dumps(
                    {
                        "type": "hello",
                        "protocol": PROTOCOL,
                        "prompt_source": True,
                        "confirm_code": True,
                        "hold": hold,
                    }
                )
            )
            await writer.drain()
            reply = await read_message(reader)
            if reply is None or reply.get("type") != "ready":
                raise HostError((reply or {}).get("message") or "The session host refused.")
        except BaseException:
            writer.close()  # Timed out too: a long-running caller must not leak it.
            raise
        return reader, writer

    try:
        # A host whose loop is wedged accepts the connection and never answers.
        reader, writer = await asyncio.wait_for(hello(), timeout)
    except TimeoutError:
        raise HostError(f"The session host did not answer within {timeout:g} s.") from None
    peer = Peer(reader, writer, object(), allowed=frozenset())
    serving = asyncio.create_task(peer.serve())
    try:
        yield peer
    finally:
        peer.close()
        await asyncio.gather(serving, return_exceptions=True)


async def notify_host(entry: HostEntry, method: str, *args) -> None:
    """Make one call on a host without attaching to it (`stop`, `cancel`)."""
    async with _host_peer(entry) as peer:
        peer.notify(method, *args)


async def request_host(entry: HostEntry, method: str, *args, timeout: float = 10.0):
    """Make one call on a host without attaching to it, and return its answer."""
    async with _host_peer(entry) as peer:
        try:
            return await asyncio.wait_for(peer.request(method, *args), timeout)
        except TimeoutError:
            raise HostError(f"The session host did not answer within {timeout:g} s.") from None
