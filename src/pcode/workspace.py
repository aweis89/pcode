"""A workspace can be deleted while a session is still working in it.

Session worktrees are removed from outside the session that owns them: another
session merges and removes it, `/worktree clean` sweeps it, someone runs `git
worktree prune`. Every tool in this process then resolves paths against a
directory that is gone.

Harness reports that as a retryable failure, on the assumption that the model
destroyed its own working directory and can `cd` out of it. Here the working
directory is the workspace, fixed for the whole run, so no command the model
can write will succeed -- a `cd /tmp` prefix does not help, because the tool
chdirs into the workspace before running it. Retrying only spends the tool
budget and ends the turn with a message blaming the model. Recreate a session
worktree where it was (`WorkspaceRecovery`), telling the model only when files
may be missing from it. Failing that, stop on the first call, and name the
directory that disappeared.
"""

from collections.abc import Awaitable, Callable
from contextvars import ContextVar
from pathlib import Path

from pydantic_ai.capabilities import AbstractCapability
from pydantic_ai.exceptions import ToolFailed
from pydantic_ai.workspaces import WorkspaceUnavailableError

from pcode.error_report import workspace_gone


class WorkspaceGoneError(Exception):
    """The workspace directory disappeared; nothing in the run can recover.

    Deliberately not `ModelRetry`: the model has no move that fixes it.
    """


def require_workspace(workspace: Path) -> None:
    """Raise `WorkspaceGoneError` unless tools can still run in `workspace`."""
    if gone := workspace_gone(workspace):
        raise WorkspaceGoneError(gone)


class WorkspaceRecovery:
    """What the runs of one turn, or one side question, share to get their workspace back.

    `notes` is the session's list of notices about recreated workspaces and
    `told` how many of them the conversation knows already. Each run hears the
    ones added since, a sub-agent only those from its own time.
    """

    def __init__(
        self,
        workspace: Path,
        restore: Callable[[], Awaitable[None]],
        notes: list[str],
        told: int,
        on_told: Callable[[int], None] = lambda count: None,
    ) -> None:
        self.workspace = Path(workspace)
        self.restore = restore
        self.notes = notes
        self.told = told
        self.on_told = on_told
        self._owner: str | None = None
        self._seen: dict[str, int] = {}

    def start(self, run_id: str) -> None:
        """The first run is the turn's own; any other is a sub-agent of it."""
        if self._owner is None:
            self._owner = run_id
        self._seen[run_id] = self.told if run_id == self._owner else len(self.notes)

    def news(self, run_id: str) -> str:
        """Notices this run has not heard, which it now has."""
        seen = self._seen.get(run_id, len(self.notes))
        self._seen[run_id] = len(self.notes)
        if run_id == self._owner:
            self.on_told(len(self.notes))
        return "\n".join(self.notes[seen:])


recovery: ContextVar[WorkspaceRecovery | None] = ContextVar("workspace_recovery", default=None)

CHECK_FILES = "Check which of your earlier changes are still there before relying on them."


class WorkspaceGuard(AbstractCapability):
    """Keep the workspace there for a run: checked at its start and around each tool call.

    The run-start check comes first in the capability list, so it names the
    missing directory before Harness's own capabilities fail on it with a
    generic `WorkspaceUnavailableError`. They read it again before every model
    request, hence the check after a tool as well.
    """

    def __init__(self, workspace: Path) -> None:
        self.workspace = Path(workspace)

    def _recovery(self) -> WorkspaceRecovery | None:
        # An isolated worker runs in its own checkout, which is not the session's.
        found = recovery.get()
        return found if found is not None and found.workspace == self.workspace else None

    async def before_run(self, ctx) -> None:
        require_workspace(self.workspace)
        if (session := self._recovery()) is not None:
            session.start(ctx.run_id)
            self._tell(ctx, session)

    def _tell(self, ctx, session: WorkspaceRecovery) -> None:
        if news := session.news(ctx.run_id):
            ctx.enqueue(f"{news}\n{CHECK_FILES}")

    async def _recover(self) -> str:
        """Bring a deleted workspace back, or raise; what may be missing from it, if anything."""
        if not workspace_gone(self.workspace):
            return ""
        session = self._recovery()
        before = len(session.notes) if session is not None else 0
        if session is not None:
            await session.restore()
        require_workspace(self.workspace)
        return "\n".join(session.notes[before:]) if session is not None else ""

    async def wrap_tool_execute(self, ctx, *, call, tool_def, args, handler):
        if lost := await self._recover():
            # The call assumed files that may be missing: not run, and said so once.
            self._recovery().news(ctx.run_id)
            raise ToolFailed(f"Not run. {lost}\n{CHECK_FILES}")
        try:
            result = await handler(args)
        except WorkspaceUnavailableError as error:
            lost = await self._recover()
            raise ToolFailed(
                f"The workspace was deleted while this ran, and recreated. {lost}\n{CHECK_FILES}"
            ) from error
        await self._recover()
        if (session := self._recovery()) is not None:
            self._tell(ctx, session)
        return result
