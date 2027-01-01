"""The hosts this terminal can turn to: picking one, starting one, replacing one.

`SessionHosts` is held by the terminal (`PreviewApp`) as `session_hosts`. It
finds or starts the host a command asks for (`/attach`, `/fork`, `/new PROMPT`,
`/restart`) and has the terminal's `SessionConnection` turn to it. What the
terminal shows, and who runs that, is the connection's.
"""

from __future__ import annotations

import asyncio
from collections.abc import Callable
from pathlib import Path
from typing import TYPE_CHECKING

from pcode.session_connection import Exit, Previous, State
from pcode.session_paths import workspace_present
from pcode.ui import Activity

if TYPE_CHECKING:
    from pcode.popups import Popups
    from pcode.session_connection import SessionConnection
    from pcode.ui import Transcript


def stopped_session(selector: str, root: Path | None = None) -> str | None:
    """The saved session `--attach SELECTOR` means when no running host matches it.

    A stopped host's ID still finds its session while /attach lists it; any
    session ID prefix finds a saved session.
    """
    from pcode.host_protocol import list_hosts, list_stopped
    from pcode.sessions import SessionError, resolve_session

    if any(
        entry.id.startswith(selector) or entry.session_id.startswith(selector)
        for entry in list_hosts()
    ):
        return None  # One host, or an ambiguous prefix find_host reports.
    stopped = {
        entry.session_id
        for entry in list_stopped(session_dir=root)
        if entry.id.startswith(selector)
    }
    if len(stopped) == 1:
        return stopped.pop()
    if selector == "latest":
        return None  # A word to resolve_session, not an ID.
    try:
        return resolve_session(selector, root).name
    except SessionError:
        return None


class SessionHosts:
    """Finds, starts and replaces hosts for the terminal's `connection` to turn to.

    `prompt` gives the editor's session, which starts after this does.
    """

    def __init__(
        self,
        transcript: Transcript,
        activity: Activity,
        popups: Popups,
        connection: SessionConnection,
        *,
        prompt: Callable[[], object],
    ) -> None:
        self.transcript = transcript
        self.activity = activity
        self.popups = popups
        self.connection = connection
        self._prompt = prompt

    @property
    def controller(self):
        return self.connection.controller

    async def _connect(self, launch):
        return await launch.connect(self.connection.terminal.view, self.activity)

    def _check_runs_here(self, what: str) -> None:
        """Hosts are started on this machine, where a remote session's files are not."""
        from pcode.remote import HostError

        if (launch := self.connection.remote_launch) is not None:
            raise HostError(
                f"This session runs {launch.where}. {what} is not supported there yet; "
                "use `pcode env attach` in another terminal."
            )

    # Showing another session

    async def switch_session(self, argument: str = "") -> None:
        """`/attach`: pick a running host (or start one) and show it in this terminal."""
        from pcode.host_protocol import find_host, forget_stopped, list_hosts, list_stopped

        connection = self.connection
        session_dir = self.controller.session_dir
        previous = argument == "-"
        if previous:
            if connection.previous.host is None:
                # The session left ran in this terminal: carry it on in a host.
                if connection.previous.session:
                    await self.open_saved_session(
                        connection.previous.session, connection.active_session_id()
                    )
                return
            argument = connection.previous.host
        current = connection.runtime.id if connection.hosted else None
        if argument:
            try:
                entry = await asyncio.to_thread(find_host, argument)
            except LookupError as error:
                # Its host stopped once idle: carry the conversation on instead.
                stopped = (
                    connection.previous.session
                    if previous
                    else await asyncio.to_thread(stopped_session, argument, session_dir)
                )
                if stopped:
                    forget_stopped(stopped)
                    await self.open_saved_session(stopped, connection.active_session_id())
                    return
                self.transcript.warning(
                    f"The previous session ({argument}) is no longer running; /attach lists "
                    "the ones that are."
                    if previous
                    else str(error)
                )
                return
            if entry.id == current:
                self.transcript.flash("This terminal is already showing that session.")
                return
            await self.attach_host(entry)
            return
        # Opened even with none listed: its new-session key starts an empty one.
        entries = await asyncio.to_thread(
            lambda: list_hosts() + list_stopped(session_dir=session_dir)
        )
        from pcode import host_ui
        from pcode.host_protocol import code_fingerprint

        code = code_fingerprint()
        async with self.popups.open(layout="sheet", title=host_ui.TITLE, pick=True) as surface:
            picked = await surface.pick(
                host_ui.host_items(entries, current, code=code),
                title=host_ui.TITLE,
                header=host_ui.header(entries),
                empty=host_ui.empty(entries),
                match="substring",
                actions=(host_ui.NEW_SESSION, host_ui.STOP),
                style=self._prompt().app.style,
            )
        choice = host_ui.choice(picked)
        if choice is None:
            return
        action, identity = choice
        if action == "new":
            await self.start_host_session("")
            return
        entry = next(entry for entry in entries if entry.id == identity)
        if entry.state == "stopped":
            # Seen once chosen either way; a resumed host forgets it too.
            forget_stopped(entry.session_id)
            if action == "stop":
                self.transcript.flash(f"Removed {entry.label()[:60]} from /attach.")
                return
            await self.open_saved_session(entry.session_id, connection.active_session_id())
        elif action == "stop":
            await self.stop_other_host(entry)
        elif entry.id == current:
            self.transcript.flash("This terminal is already showing that session.")
        else:
            await self.attach_host(entry)

    # Each takes the connection's lock; `_open_saved`, `_attach` and `_start_host` are
    # for a caller that holds it, as they lead to each other.

    async def open_saved_session(self, identity: str, active_id: str | None) -> None:
        """Show a saved session here: where it runs, else resumed in a host or this process."""
        async with self.connection.switching():
            await self._open_saved(identity, active_id)

    async def attach_host(self, entry) -> None:
        async with self.connection.switching():
            await self._attach(entry)

    async def _open_saved(self, identity: str, active_id: str | None) -> None:
        from pcode.host_protocol import list_hosts

        running = [entry for entry in list_hosts() if entry.session_id == identity]
        if identity == active_id:
            self.transcript.flash("This session is already active.")
        elif running:
            # Shown where it runs: resuming the saved session would continue a copy.
            await self._attach(running[0])
        elif self.connection.hosted or self.connection.state is State.LOST:
            await self._start_host(resume=identity)
        else:
            # In this process, where stopping half way would leave it neither session.
            await self.connection.commit_switch()
            await self.controller.resume_session(identity)

    async def _attach(self, entry) -> None:
        from pcode.host_protocol import list_hosts
        from pcode.remote import HostError, HostLaunch

        connection = self.connection
        try:
            with self.activity.waiting(f"Connecting to session {entry.id}"):
                controller, welcome = await self._connect(HostLaunch.running(entry))
        except HostError:
            # Picked from a list read a moment ago, and stopped since for being idle.
            gone = all(other.id != entry.id for other in list_hosts())
            if not (gone and entry.session_id):
                raise
            await self._open_saved(entry.session_id, connection.active_session_id())
            return
        await connection.adopt_controller(controller, welcome, f"Switched to session {entry.id}")

    async def stop_other_host(self, entry) -> None:
        from pcode.remote import stop_entry

        if self.connection.active_host_id() == entry.id:
            self.connection.stop_host("")
            return
        with self.activity.waiting(f"Stopping session {entry.id}"):
            await stop_entry(entry)
        self.transcript.flash(f"Stopped session {entry.id} ({entry.label()[:60]}).")

    # Starting a host

    async def connect_or_respawn(self, launch):
        """Connect to `launch`, spawning a fresh host if a resumed host just vanished."""
        from pcode.host_protocol import list_hosts
        from pcode.remote import (
            HostError,
            HostLaunch,
            app_host_id,
            spawn_host_async,
            wait_for_exit,
        )

        try:
            return await self._connect(launch)
        except HostError:
            # `--continue` routed to an existing host that stopped before we could
            # attach (idle-stopped, or killed when an older app quit): start a new one.
            if launch.process is not None or not launch.resume:
                raise
            # Wait for the dying host process to exit and release `.lock` so we
            # don't fork the session while it is still finishing shutdown.
            if launch.pid is not None:
                await wait_for_exit(launch.pid, timeout=15.0)
            hosts = list_hosts(launch.directory)
            # Another live host (e.g. a `/restart` successor) may already own it.
            existing = next((other for other in hosts if other.session_id == launch.resume), None)
            if existing is not None:
                if existing.id == launch.id:
                    raise
                return await self._connect(HostLaunch.running(existing))
            controller = self.controller
            workspace = controller.workspace
            if not workspace_present(workspace):
                from pcode.app import _resumed_workspace
                from pcode.sessions import read_info, resolve_session

                path = resolve_session(launch.resume, controller.session_dir, Path.cwd())
                info = read_info(path)
                # Off the loop: it may wait for a removal, and run the setup.
                workspace = (await asyncio.to_thread(_resumed_workspace, info, None)).resolve()
            identity, process, log = await spawn_host_async(
                identity=app_host_id(launch.directory),
                model=controller.model,
                workspace=workspace,
                resume=launch.resume,
                session_dir=controller.session_dir,
                directory=launch.directory,
            )
            return await self._connect(
                HostLaunch(identity, process, log, directory=launch.directory)
            )

    async def fork_session(self, prompt: str) -> None:
        """`/fork`: continue a copy of this conversation in a host of its own.

        The copy has this conversation's active branch, up to its last settled
        step when a turn is running, and in git a worktree of its own started
        from the commit this workspace is on.
        """
        from pcode import worktree

        identity = self.connection.active_session_id()
        if identity is None:  # `fork` checked; the session cannot go unsaved since.
            return
        self._check_runs_here("/fork")
        workspace = self.controller.workspace
        if await asyncio.to_thread(worktree.head_commit, workspace) is None:
            outside = await asyncio.to_thread(worktree.main_checkout, workspace) is None
            why = "is not a git checkout" if outside else "has no commit to branch from"
            self.transcript.note(f"{workspace} {why}, so the fork shares it with this session.")
        elif await asyncio.to_thread(worktree.is_dirty, workspace):
            self.transcript.note(
                "Uncommitted changes here stay behind: the fork's worktree starts from HEAD."
            )
        await self.start_host_session(prompt, resume=identity, fork=True)

    async def start_host_session(
        self,
        prompt: str = "",
        *,
        resume: str | None = None,
        note: str | None = None,
        fork: bool = False,
        task_id: str | None = None,
        worktree_flag: bool | None = None,
    ) -> None:
        """Start a host for a new (or resumed) conversation beside this one.

        A new one starts from the main checkout, so with the worktree setting on
        it gets its own worktree rather than sharing this one. A `fork` of
        `resume` continues a copy of it in a worktree cut from this one's HEAD.
        With a prompt it is left working in the background; without, this
        terminal switches to it.
        """
        connection = self.connection
        if prompt and connection.lock.locked():
            await self._wait_for_turn(prompt, fork=fork, task_id=task_id)
        # One with a prompt is not called off: the host is to have it first.
        async with connection.lock if prompt else connection.switching():
            await self._start_host(
                prompt,
                resume=resume,
                note=note,
                fork=fork,
                task_id=task_id,
                worktree_flag=worktree_flag,
            )

    def _keep_prompt(self, command: str, prompt: str, error: BaseException) -> None:
        """The host `prompt` was for never got it: offer it to send again, or name it."""
        if not isinstance(error, Exception):  # Cancelled, by this terminal's exit.
            self.connection.not_sent([prompt], "this terminal is exiting")
        elif not self.connection.terminal.offer_draft(f"{command} {prompt}"):
            self.connection.not_sent([prompt], "its session host did not start")

    @staticmethod
    async def _stop_unused(process, *, resumed: bool) -> None:
        """Stop a host started here that no terminal shows and no prompt reached."""
        if process.poll() is not None:
            return
        if resumed:
            # Killed, as stopping it would tidy a worktree its session goes on in.
            process.kill()
            await asyncio.to_thread(process.wait)
        else:
            # It removes what it made for itself, once any setup under way ends.
            process.terminate()

    async def _wait_for_turn(self, prompt: str, *, fork: bool, task_id: str | None) -> None:
        """Another change of process is under way; an exit meanwhile must not lose `prompt`."""
        try:
            async with self.connection.lock:
                pass
        except BaseException as error:
            if not task_id:
                self._keep_prompt("/fork" if fork else "/new", prompt, error)
            raise

    async def _start_host(
        self,
        prompt: str = "",
        *,
        resume: str | None = None,
        note: str | None = None,
        fork: bool = False,
        task_id: str | None = None,
        worktree_flag: bool | None = None,
    ) -> None:
        from pcode import worktree
        from pcode.remote import spawn_host_async, wait_for_host

        self._check_runs_here("Starting another session from it")
        connection, current = self.connection, self.controller
        workspace = current.workspace
        base = workspace if resume else worktree.main_checkout(workspace) or workspace
        if fork:
            waiting = f"Forking {resume[:8]} into a new session host"
        elif resume:
            waiting = f"Resuming {resume[:8]} in a new session host"
        elif task_id:
            waiting = f"Starting task {task_id} in a new session host"
        else:
            waiting = "Starting a session host"
        use_worktree = fork if worktree_flag is None else worktree_flag
        wait = self.activity.begin_wait(waiting)
        process = None
        try:
            spawn_kwargs = {
                "model": current.model,
                "workspace": base,
                "resume": resume,
                "session_dir": current.session_dir,
                "sandbox": connection.terminal.sandbox_enabled() if fork else None,
                "fork": fork,
                # The prompt goes on top of a turn still running here; without
                # one, that turn's prompt comes back to edit (`SavedSession.fork`).
                "fork_keep_turn": fork and bool(prompt),
                "worktree": use_worktree,
            }
            if task_id is not None:
                spawn_kwargs["task_id"] = task_id
            identity, process, log = await spawn_host_async(**spawn_kwargs)
            if task_id:
                from pcode.tasks import TaskError, TaskStore

                try:
                    TaskStore(base).update_claim(task_id, owner_pid=process.pid, host_id=identity)
                except OSError, TaskError:
                    pass
            self.transcript.note(f"Starting session {identity}… (log: {log})")
            if prompt:
                # Its state goes nowhere: this terminal stays on its own session.
                controller, _ = await wait_for_host(identity, None, Activity(), process, log)
            else:
                controller, welcome = await wait_for_host(
                    identity, connection.terminal.view, self.activity, process, log
                )
        except BaseException as error:
            if process is not None:
                await self._stop_unused(process, resumed=bool(resume) and not fork)
            # Release only if spawn never started or the child host already exited; a
            # still-running host owns the claim and will bind or release it itself.
            if task_id and (process is None or process.poll() is not None):
                from pcode.tasks import TaskError, TaskStore

                try:
                    TaskStore(base).release_claim(task_id)
                except OSError, TaskError:
                    pass
            if prompt and not task_id:  # A task keeps its own.
                self._keep_prompt("/fork" if fork else "/new", prompt, error)
            raise
        finally:
            self.activity.end_wait(wait)
        if prompt:
            controller.submit(prompt, "queue")
            # Just started, so the one to look in on: `/attach -` goes there.
            connection.previous = Previous(identity, controller.runtime.session_id or None)
            controller.close()
            what = f"Forked into session {identity}, which is" if fork else f"Session {identity} is"
            self.transcript.note(
                f"{what} working on it in the background. "
                "Ctrl+^ (or /attach -) shows it, /attach lists every session; "
                "this terminal stays here."
            )
            connection.terminal.watch_hosts()
            connection.ask_to_move_when_idle()
            return
        if fork:
            what = f"Forked into session {identity}"
        elif resume:
            what = f"Resumed {resume} in session host {identity}"
        else:
            what = f"New session {identity}"
        try:
            await connection.adopt_controller(
                controller, welcome, f"{note} ({identity})" if note else what
            )
        except BaseException:
            if connection.controller is not controller:  # Called off, or could not leave.
                await self._stop_unused(process, resumed=bool(resume) and not fork)
            raise

    # Replacing a host with one on the code now installed

    async def restart_host(self) -> None:
        """`/restart`: replace the host shown, and show the new one here."""
        async with self.connection.lock:
            await self.replace_host()

    async def replace_host(self) -> None:
        """`restart_host`, for a caller holding the connection's lock.

        The host starts its successor itself, which keeps its environment and
        remote profile: this terminal may have attached from another project.
        So is one older than that, or with nothing saved to resume (a fresh
        host on the new code replaces it).
        """
        from pcode.host_protocol import list_hosts
        from pcode.remote import wait_for_exit

        connection = self.connection
        if not connection.hosted:
            return  # Restarted meanwhile into a session this terminal does not show.
        self._check_runs_here("/restart")
        runtime = connection.runtime
        busy = bool(self.activity.busy or self.activity.queued_prompts)
        entry = next((e for e in await asyncio.to_thread(list_hosts) if e.id == runtime.id), None)
        if entry is None and busy:
            # Stopping it from here would lose the turn it is running.
            self.transcript.warning(
                "The session host did not restart: its entry is gone, so it cannot be "
                "asked to continue its turn in a successor. Wait or cancel, then /restart."
            )
            return
        # One block for both ways: what is typed meanwhile is for whichever host
        # comes of it, never for the one about to be stopped.
        with connection.replacing_host():
            if entry is not None and await self._replaced_itself(entry, busy=busy):
                return
            # Kept: the new host resumes in the same worktree.
            runtime.stop(keep_worktree=True)
            try:
                with self.activity.waiting("Stopping the session host"):
                    await wait_for_exit(runtime.pid)
                if runtime.session_id:
                    await self._start_host(
                        resume=runtime.session_id, note="Restarted on the current pcode"
                    )
                else:
                    await self._start_host("")
            except asyncio.CancelledError:
                # Exiting with no host in its place: as after `/stop`.
                if connection.runtime is runtime:
                    connection.exit = Exit.STOP_HOST
                raise

    async def _replaced_itself(self, entry, *, busy: bool) -> bool:
        """Have the host shown start its own successor, and show that one.

        False when it cannot, and may be replaced from here: too old for it, or
        with nothing to resume. Any other failure is said, and changes nothing.
        """
        from pcode.host_protocol import NOTHING_TO_RESUME
        from pcode.remote import TOO_OLD_TO_RESTART, HostError, restart_entry, wait_for_host
        from pcode.rpc import RemoteError

        connection = self.connection
        replaced, runtime = connection.controller, connection.runtime
        successor = skipped = ""
        try:
            with self.activity.waiting("Restarting the session host"):
                # Idle, an interrupting restart is a plain one.
                successor, skipped = await restart_entry(entry, interrupt=True)
                if successor:
                    controller, welcome = await wait_for_host(
                        successor, connection.terminal.view, self.activity
                    )
        except (OSError, HostError, RemoteError) as error:
            stopped = getattr(replaced, "host_stopped", False)
            message = f"The session host did not restart: {error}"
            if successor:
                message += f" /attach {successor} shows its successor once it is up."
            elif stopped and runtime.session_id:
                message += f" pcode --continue {runtime.session_id} resumes it."
            if stopped:
                self.connection.session_gone()
            self.transcript.error(message)
            return True
        if successor:
            await connection.adopt_controller(
                controller, welcome, f"Restarted on the current pcode ({successor})"
            )
            return True
        if busy or skipped not in (TOO_OLD_TO_RESTART, NOTHING_TO_RESUME):
            # Busy (a host too old to interrupt): stopping it would lose the turn.
            self.transcript.warning(f"The session host did not restart: {skipped}.")
            return True
        return False

    async def restart_stale_hosts(self) -> None:
        """`/restart all`: every host on older pcode restarts, this terminal's own last.

        Each other host starts its own successor, so it keeps its environment
        rather than taking this terminal's. A busy one's turn stops at a
        checkpoint and its successor continues it, as `/restart` does.
        """
        from pcode.host_protocol import code_fingerprint, list_hosts
        from pcode.remote import restart_and_report

        own = self.connection.runtime.id if self.connection.hosted else None
        code = await asyncio.to_thread(code_fingerprint)
        stale = [entry for entry in await asyncio.to_thread(list_hosts) if entry.stale(code)]
        others = [entry for entry in stale if entry.id != own]
        for entry in others:
            with self.activity.waiting(f"Restarting session {entry.id}"):
                line, failed = await restart_and_report(entry, interrupt=True)
            (self.transcript.warning if failed else self.transcript.note)(line)
        if own is not None and any(entry.id == own for entry in stale):
            await self.restart_host()
        elif not others:
            self.transcript.flash("Every session host already runs the pcode installed now.")
