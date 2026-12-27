"""The popups that pick what the terminal works on: a session, a task, a model, settings.

`SessionPickers` is a collaborator of the terminal (`PreviewApp`), which holds
one as `session_pickers`. It only picks: starting, opening and leaving sessions
is the terminal's, reached through `SessionActions`.
"""

from __future__ import annotations

import asyncio
import logging
from collections.abc import Awaitable, Callable
from contextlib import ExitStack
from dataclasses import dataclass
from pathlib import Path
from typing import TYPE_CHECKING

from pcode.popups import Popups, PopupSuperseded
from pcode.runtime import in_host

if TYPE_CHECKING:
    from pcode.controller import SessionController
    from pcode.ui import Activity, Transcript


@dataclass(frozen=True)
class SessionActions:
    """What the terminal does with a choice made here."""

    active_session_id: Callable[[], str | None]
    # Raises ValueError, naming the command, while leaving would stop this session's turn.
    check_leaving: Callable[[str], None]
    # Shows a saved session here, given its ID and the active one's.
    open_saved_session: Callable[[str, str | None], Awaitable[None]]
    # `PreviewApp.start_host_session`: a prompt, and the task it works on.
    start_host_session: Callable[..., Awaitable[None]]
    # Sends a prompt to this session as if typed, in the mode chosen for sending.
    submit: Callable[[str], None]
    # Applies `/config` arguments and returns what to say.
    apply_config: Callable[[list[str]], str]


class SessionPickers:
    """Picks a session, a task, a model or a setting, and has the terminal act on it.

    `prompt` gives the editor's session. It and `controller` are asked for each
    time: the editor starts after this does, and /attach swaps the controller.
    """

    def __init__(
        self,
        transcript: Transcript,
        activity: Activity,
        popups: Popups,
        *,
        prompt: Callable[[], object],
        controller: Callable[[], SessionController],
        actions: SessionActions,
    ) -> None:
        self.transcript = transcript
        self.activity = activity
        self.popups = popups
        self.actions = actions
        self._prompt = prompt
        self._controller = controller

    @property
    def controller(self) -> SessionController:
        return self._controller()

    @property
    def runtime(self):
        return self.controller.runtime

    async def choose_model(self, values, providers, current, auto=None):
        """The model picker; returns the choice, or None when dismissed."""
        from pcode import model_ui

        session = self._prompt()
        try:
            async with self.popups.open(layout="sheet", title=model_ui.TITLE, pick=True) as surface:
                picked = await surface.pick(
                    model_ui.model_items(values, current, auto),
                    title=model_ui.TITLE,
                    header=model_ui.HEADER,
                    empty=model_ui.EMPTY,
                    custom=model_ui.custom_pattern(),
                    # The chord that opens it closes it too.
                    cancel_keys=("c-l",),
                    style=session.app.style,
                )
        except PopupSuperseded:
            return None
        return picked.id if picked is not None else None

    async def browse_config(self) -> None:
        from pcode.config_ui import ConfigBrowser

        session = self._prompt()
        try:
            async with self.popups.open(title="Settings") as surface:
                browser = ConfigBrowser(
                    save=self.actions.apply_config,
                    input=surface.input,
                    output=surface.output,
                    style=session.app.style,
                )
                await browser.run()
        except (ValueError, OSError) as error:
            self.transcript.warning(f"Could not open configuration: {error}")

    async def choose_session(self) -> None:
        session = self._prompt()

        def load():
            # Off the event loop: the first import of pcode.sessions pulls in the
            # agent stack, and grouping by repository can still run git for an
            # unusual checkout, so the browser gets every workspace's scope ready.
            from pcode.sessions import list_sessions
            from pcode.worktree import repo_scope

            # Archived ones too: the browser hides them until asked to show them.
            records = list_sessions(self.controller.session_dir, include_archived=True)
            spaces = {Path(info.workspace).resolve() for info in records}
            scopes = {space: repo_scope(space) for space in spaces}
            scope = repo_scope(self.controller.workspace)
            return records, scopes, any(found == scope for found in scopes.values())

        with self.activity.waiting("Loading saved sessions"):
            records, scopes, any_here = await asyncio.to_thread(load)
        from pcode.session_ui import OTHER_TOOLS, SessionBrowser
        from pcode.sessions import session_root

        if not any_here:
            self.transcript.flash(
                "No saved sessions for this workspace. /import copies one from another tool."
            )
            return
        active_id = self.actions.active_session_id()
        async with self.popups.open(title="Sessions") as surface:
            browser = SessionBrowser(
                records,
                root=self.controller.session_dir or session_root(),
                workspace=self.controller.workspace,
                active_id=active_id,
                scopes=scopes,
                rich_theme=self.transcript.rich_theme,
                code_theme=self.transcript.code_theme,
                color_system=self.transcript.console.color_system,
                input=surface.input,
                output=surface.output,
                style=session.app.style,
            )
            identity = await browser.run()
        if identity == OTHER_TOOLS:
            await self.choose_outside_session()
        elif identity is not None:
            await self.actions.open_saved_session(identity, active_id)

    async def choose_outside_session(self) -> None:
        """Pick another tool's session, copy it here, and show the copy (`pcode.outside`)."""
        from pcode.outside.cli import age
        from pcode.outside.store import find, import_session
        from pcode.pick_ui import PickItem

        session = self._prompt()
        controller = self.controller
        with self.activity.waiting("Looking for sessions in your other tools"):
            listing = await find(controller.workspace, controller.session_dir)
        silent = " and ".join(listing.unreachable)
        if not listing.sessions:
            self.transcript.flash(
                "No sessions from Claude Code, Antigravity, Grok Build or Codex in this project."
                + (f" {silent} did not answer." if silent else "")
            )
            return
        found = {item.found.ref: item for item in listing.sessions}
        items = [
            PickItem(
                ref,
                item.found.title,
                detail=" · ".join(
                    filter(None, (item.found.label, age(item.found.updated), item.found.branch))
                ),
                marker="imported" if item.imported else "",
                search=f"{item.found.title}\n{item.found.label} {item.found.branch}",
            )
            for ref, item in found.items()
        ]
        try:
            async with self.popups.open(
                layout="sheet", title="Import a session", pick=True
            ) as surface:
                picked = await surface.pick(
                    items,
                    title="Import a session",
                    header="Copies it into pcode. The original is not changed."
                    + (f" {silent} did not answer." if silent else ""),
                    style=session.app.style,
                )
        except PopupSuperseded:
            return
        if picked is None:
            return
        chosen = found[picked.id]
        identity = chosen.imported
        if not identity:
            with self.activity.waiting(f"Copying from {chosen.found.label}"):
                identity = await import_session(
                    picked.id, controller.workspace, controller.model, controller.session_dir
                )
        await self.actions.open_saved_session(identity, self.actions.active_session_id())

    async def offer_after(self, starting: Awaitable[None]) -> None:
        """Start a new session, then offer other tools' sessions if the project is new here."""
        await starting
        if self.controller.model and self.controller.startup_error is None:
            await self.offer_outside_sessions()

    async def offer_outside_sessions(self) -> None:
        """In a project new to pcode, say that other tools have sessions to continue."""
        from pcode.outside.store import offer, recent_for_new_project

        controller = self.controller
        try:
            found = offer(
                await recent_for_new_project(controller.workspace, controller.session_dir)
            )
        except Exception:  # Unasked for, so never worth an error on someone's first screen.
            logging.getLogger(__name__).warning("could not look for sessions", exc_info=True)
            return
        if found:
            self.transcript.retained_note(f"Found {found} here. /import continues one in pcode.")

    async def show_session_info(self) -> None:
        from pcode.session_ui import session_info_dialog

        session = self._prompt()
        rows = await self.controller.query("session_overview")
        if in_host(self.runtime):
            from pcode.host_protocol import find_host
            from pcode.host_ui import status_rows

            try:
                entry = await asyncio.to_thread(find_host, self.runtime.id)
            except LookupError:
                host = [("Host", f"{self.runtime.id} (pid {self.runtime.pid}) · not running")]
            else:
                host = status_rows(entry)
            rows = [*host, *rows]
        async with self.popups.open(layout="sheet", title="Session") as surface:
            dialog = session_info_dialog(
                rows,
                input=surface.input,
                output=surface.output,
                style=session.app.style,
            )
            await dialog.run_async()

    async def browse_todos(self) -> None:
        """The terminal's task board: pick a task from any column and act on it.

        Rows follow Pcode.app's board columns, most in need of attention first:
        Inbox (a task's session waits, failed, or finished unseen), Running,
        Backlog, then the newest Done.
        """
        from pcode import todo_ui
        from pcode.host_protocol import list_hosts, list_stopped
        from pcode.tasks import TaskError, TaskStore, board_status

        session = self._prompt()
        store = TaskStore(self.controller.workspace)
        # Archived tasks still block (`active_blockers`), but are not listed.
        known = store.list(include_done=True, include_archived=True)
        all_tasks = [task for task in known if not task.archived]
        if not all_tasks:
            self.transcript.flash("No tasks yet. Add one with `/todo <title>`.")
            return
        hosts = {}
        if any(task.session_id and not task.done for task in all_tasks):
            # Stopped first, so a session's running host wins over a remembered one.
            entries = await asyncio.to_thread(
                lambda: list_stopped(session_dir=self.controller.session_dir) + list_hosts()
            )
            hosts = {entry.session_id: entry for entry in entries if entry.session_id}
        blockers = {task.id: store.active_blockers(task, known) for task in all_tasks}
        statuses = {
            task.id: board_status(task, hosts.get(task.session_id), bool(blockers[task.id]))
            for task in all_tasks
        }
        items = [
            todo_ui.item(task, statuses[task.id], blockers[task.id])
            for task in todo_ui.order(all_tasks, statuses)
        ]

        try:
            async with self.popups.open(title="Tasks") as surface:
                picked = await surface.pick(
                    items,
                    title=f"Tasks ({store.project.name})",
                    empty="No matching tasks.",
                    style=session.app.style,
                )
        except PopupSuperseded:
            return
        if picked is None:
            return
        try:
            task = store.get(picked.id)
        except TaskError as error:
            self.transcript.error(str(error))
            return

        status = statuses.get(task.id, "")
        actions = todo_ui.actions(task, blocked=bool(store.active_blockers(task, known)))
        try:
            async with self.popups.open(title=task.title) as surface:
                chosen = await surface.pick(
                    actions,
                    title=f"{task.id}: {task.title}",
                    style=session.app.style,
                )
        except PopupSuperseded:
            return
        if chosen is None:
            return

        try:
            await self._todo_action(chosen.id, task, status, store)
        except (OSError, TaskError, ValueError) as error:
            self.transcript.error(str(error))

    async def _todo_action(self, action: str, task, status: str, store) -> None:
        """Carry out one `/todo` action on `task` (`todo_ui.actions` lists them)."""
        from pcode import todo_ui, worktree
        from pcode.host_protocol import forget_stopped

        if action == "details":
            self.transcript.note(todo_ui.details(task, status))
        elif action == "edit":
            await self._edit_task(task, store)
        elif action == "open":
            if task.session_id != self.actions.active_session_id():
                self.actions.check_leaving("/todo")
                # A host that stopped before anyone saw its result is listed until opened.
                forget_stopped(task.session_id)
            await self.actions.open_saved_session(task.session_id, self.actions.active_session_id())
        elif action == "done":
            updated = store.update(task.id, done=True)
            self.transcript.flash(f"Marked {updated.id} done: {updated.title}")
        elif action == "reopen":
            updated = store.update(task.id, done=False)
            self.transcript.flash(f"Reopened {updated.id}: {updated.title}")
        elif action == "delete":
            removed = store.delete(task.id)
            self.transcript.flash(f"Deleted task {removed.id}: {removed.title}")
        elif action == "take":
            claimed = store.claim(task.id)
            try:
                self.controller.bind_task(claimed.id)
                self.actions.submit(claimed.prompt_text())
            except BaseException:
                store.release_claim(claimed.id)
                raise
        elif action == "start":
            if not self.controller.model:
                raise ValueError("Starting a task session needs a model.")
            can_branch = worktree.can_branch(self.controller.workspace)
            claimed = store.claim(task.id)
            await self.actions.start_host_session(
                claimed.prompt_text(),
                task_id=claimed.id,
                worktree_flag=can_branch,
            )

    async def _edit_task(self, task, store) -> None:
        """Open the task's Markdown file in $EDITOR, then check it still parses."""
        from pcode.links import editor_command
        from pcode.tasks import TaskError

        path = store.task_path(task.id)
        try:
            command = editor_command(path, None)
        except RuntimeError as error:
            self.transcript.error(f"Could not edit {task.id}: {error}")
            return
        with ExitStack() as stack:
            try:
                async with self.popups.open(title=task.title):
                    error = await self.popups.run_editor(command, stack)
            except PopupSuperseded:
                return
        if error is not None:
            self.transcript.error(f"Could not edit {task.id}: {error}")
            return
        try:
            edited = store.get(task.id)
        except TaskError as error:
            # `TaskStore.list` skips a file that does not parse: say where it is.
            self.transcript.error(f"{error} Fix it in {path} or `/todo` will not list it.")
            return
        self.transcript.flash(f"Saved {edited.id}: {edited.title}")
