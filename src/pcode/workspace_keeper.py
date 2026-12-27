"""Keeping a session's worktree in place, whoever deletes it.

`WorkspaceKeeper` is a collaborator of `SessionController`, which holds one as
`controller.workspace_keeper`. Each turn and side question starts through it:
a worktree deleted meanwhile is recreated first, and one deleted while the
agent runs is recreated by the run itself (`pcode.workspace.WorkspaceGuard`).
The model hears about it only when files may be missing. The user then gets a
quiet note, or a warning when something needs them.
"""

from __future__ import annotations

import asyncio
import io
import os
from contextlib import suppress
from datetime import datetime
from functools import partial
from typing import TYPE_CHECKING

from pcode.session_paths import workspace_present

if TYPE_CHECKING:
    from pcode.controller import SessionController


def session_owners(info) -> tuple[str, ...]:
    """A session and the one it was copied from: both may tidy its worktree."""
    return () if info is None else (info.id, info.forked_from or "")


def _created(info) -> float:
    try:
        return datetime.fromisoformat(info.created).timestamp()
    except AttributeError, TypeError, ValueError:
        return 0


class WorkspaceKeeper:
    def __init__(self, controller: SessionController) -> None:
        self.controller = controller
        # Notices that a recreated workspace may lack files, and how many of
        # them the conversation's model has been told.
        self.notes: list[str] = []
        self._told = 0
        # A side question and the main turn may both find it deleted at once.
        self._lock = asyncio.Lock()

    async def start_turn(self) -> None:
        """Before the conversation's own turn, in the task that runs it."""

        def told(count: int) -> None:
            self._told = count

        self._watch(self._told, told)
        await self.restore(show_status=True)

    async def start_side_question(self) -> None:
        """Before a `/btw`, whose model hears only what happens from here on.

        The status line is left alone: it is the main turn's.
        """
        self._watch(len(self.notes))
        await self.restore()

    def _watch(self, told: int, on_told=lambda count: None) -> None:
        """Let the runs about to start from this task, which inherit its context, recover."""
        from pcode.workspace import WorkspaceRecovery, recovery

        restore = partial(self.restore, at_tip=True)
        workspace = self.controller.workspace
        recovery.set(WorkspaceRecovery(workspace, restore, self.notes, told, on_told))

    async def restore(self, *, show_status: bool = False, at_tip: bool = False) -> None:
        """Recreate the session's worktree if it was deleted from elsewhere.

        Not one removed or left on purpose. `at_tip` is for a run under way
        (see `worktree_recovery.restore`). Also delivers the notice when
        another process recreated it since the last turn.
        """
        from pcode.worktree_recovery import restore, take_notice

        controller = self.controller
        workspace = controller.workspace
        async with self._lock:
            if controller.workspace_removed:
                return
            session = getattr(controller.runtime, "session", None)
            info = session.info if session is not None else None
            if not workspace_present(workspace):
                if info is not None and info.workspace != str(workspace):
                    return  # Repointed on purpose (it was left or removed here).
                owners = (controller.worktree_owner, *session_owners(info))
                if show_status:
                    controller.activity.status = "Recreating workspace…"
                try:
                    await asyncio.to_thread(
                        restore, workspace, owners, io.StringIO(), at_tip=at_tip
                    )
                finally:
                    if show_status:
                        controller.activity.status = "Waiting for model…"
                try:
                    os.getcwd()
                except FileNotFoundError:  # The old folder; the new one has the same path.
                    with suppress(OSError):
                        os.chdir(workspace)
            identity = info.id if info is not None else controller.worktree_owner or ""
            if notice := take_notice(workspace, identity, _created(info)):
                self.notes.append(notice.text)
                if notice.warning:
                    controller.view.warning(notice.warning)
                else:
                    controller.view.note("Worktree recreated")
