"""Workspace control capability and instructions for the global Conductor agent.

The Conductor runs without coding/filesystem/shell tools. Its job is triaging,
summarizing, and managing other pcode sessions and tasks across projects:
- Read-only workspace inspection (`list_workspace_sessions`,
  `get_workspace_context`, `list_tasks`) is available to both Conductor and its
  read-only fan-out workers.
- Mutating workspace actions (`mark_sessions_read`, `mark_sessions_done`,
  `star_sessions`, `close_workspace_panes`, `open_session`, `update_task`) are
  parent-only and route over the host RPC channel (`workspace_action`) straight
  to Pcode.app's `PCodeWorkspace`.
- Current UI scope (`All projects` vs a specific project, plus the currently
  viewed session) is injected once per user turn as a `<conductor-context>`
  text part so the cached prompt prefix never changes.
"""

from __future__ import annotations

import asyncio
import json
from collections.abc import Awaitable, Callable
from pathlib import Path
from typing import Any, Literal

from pydantic_ai import ModelRetry, RunContext, Tool
from pydantic_ai.capabilities import Capability
from pydantic_ai.exceptions import ToolFailed
from pydantic_ai.messages import ToolReturnPart, UserPromptPart
from pydantic_ai.tools import ToolDefinition

from pcode.host_protocol import list_hosts as discover_hosts
from pcode.host_protocol import list_stopped
from pcode.steering import run_request
from pcode.worker_channel import current_worker

WorkspaceAction = Callable[[str, dict | None], Awaitable[dict | None]]
ContextProvider = Callable[[], dict[str, Any] | None]

SessionStateFilter = Literal["all", "running", "waiting", "idle", "failed"]

CONDUCTOR_INSTRUCTIONS = """\
You are Pcode's global Conductor — a project-independent control plane for \
inspecting, summarizing, triaging, and managing pcode agent sessions and board \
tasks across all projects.

You intentionally do not have filesystem editing, shell, or coding tools. If a \
project needs code changes, git operations, or tests, steer or message the \
appropriate project session with `send_to_host` (or ask it a read-only side \
question with `ask_host`).

Workflow:
- Start with `list_workspace_sessions` (which reflects Pcode.app's real sidebar \
state: unread badges, running/waiting/failed status, explicit `attention` flags \
from `notify_user`, starred state, project grouping, and linked board tasks) or \
`get_workspace_context`.
- When summarizing or triaging Inbox / multiple sessions, check `attention` \
flags and failures first, then delegate parallel read-only workers via \
`delegate_task` so each worker reads transcripts (`read_session`) and inspects \
live hosts (`inspect_host`) without bloating this conversation. Only call \
`ask_host` (read-only) when a session's last turn is ambiguous about whether \
the work or git/PR steps actually finished.
- When the user says "this project" or "this session", use the active scope and \
selection from `<conductor-context>` (or call `get_workspace_context`).
- For bulk state changes (`mark_sessions_read`, `mark_sessions_done`, \
`star_sessions`, `close_workspace_panes`, `update_task`), report clearly which \
sessions/tasks were updated and note any that had no linked board task or were \
skipped.
- Keep responses concise, structured, and scannable — lead with what needs \
attention (questions/blockers/waiting/failed), then anything not actually done, \
then genuinely completed items ready to mark read or done."""

WORKER_INSTRUCTIONS = (
    "You are a read-only triage worker for Pcode's Conductor. Use "
    "`list_workspace_sessions`, `get_workspace_context`, `list_tasks`, "
    "`list_hosts`, `inspect_host`, `search_sessions`, and `read_session` to "
    "gather concise, accurate facts and return a crisp summary."
)

PARENT_ONLY_TOOLS = frozenset(
    {
        "mark_sessions_read",
        "mark_sessions_done",
        "star_sessions",
        "close_workspace_panes",
        "open_session",
        "update_task",
    }
)


def _in_worker(ctx: RunContext) -> bool:
    return (
        current_worker() is not None
        or getattr(getattr(ctx, "agent", None), "name", None) == "worker"
    )


def _is_aside(ctx: RunContext) -> bool:
    """Side questions (`/btw`) must not receive `<conductor-context>` after the question."""
    from pcode.aside_guard import AsideGuard

    capabilities = getattr(ctx, "capabilities", None) or {}
    return any(isinstance(c, AsideGuard) for c in capabilities.values())


def _format_conductor_context(context: dict[str, Any] | None) -> str:
    if not isinstance(context, dict) or not context:
        return ""
    lines: list[str] = []
    profile_name = str(context.get("profile_name") or "").strip()
    if profile_name:
        lines.append(f"Profile: {profile_name}")
    scope = str(context.get("scope") or "all").strip()
    project_name = str(context.get("project_name") or "").strip()
    project_path = str(context.get("project_path") or "").strip()
    if scope == "project" and (project_name or project_path):
        label = (
            f"{project_name} ({project_path})"
            if project_name and project_path
            else (project_name or project_path)
        )
        lines.append(f"Active scope: project {label}")
    else:
        lines.append("Active scope: all projects")
        if project_name or project_path:
            label = (
                f"{project_name} ({project_path})"
                if project_name and project_path
                else (project_name or project_path)
            )
            lines.append(f"Focused project in window: {label}")
    selected_id = str(context.get("selected_session_id") or "").strip()
    selected_title = str(context.get("selected_session_title") or "").strip()
    if selected_id:
        title_part = f" ({selected_title})" if selected_title else ""
        lines.append(f"Selected session: {selected_id}{title_part}")
    counts = []
    for key, label in (
        ("unread_count", "unread"),
        ("running_count", "running"),
        ("waiting_count", "waiting"),
        ("attention_count", "needs attention"),
        ("failed_count", "failed"),
    ):
        value = context.get(key)
        if isinstance(value, int) and value > 0:
            counts.append(f"{value} {label}")
    if counts:
        lines.append("Fleet counts: " + ", ".join(counts))
    return "<conductor-context>\n" + "\n".join(lines) + "\n</conductor-context>"


def _active_conductor_profile_id() -> str:
    """Resolve the active Conductor profile ID for detached fallback filtering."""
    import os

    from pcode.preferences import load_preferences
    from pcode.profiles import DEFAULT_PROFILE_ID, load_profiles

    raw = (
        os.environ.get("PCODE_PROFILE_ID")
        or (load_preferences().get("conductor_profile") or "")
        or DEFAULT_PROFILE_ID
    ).strip()
    cfg = load_profiles()
    matched = cfg.profile(raw) if raw else None
    return (matched.id if matched else DEFAULT_PROFILE_ID).upper()


def _matches_conductor_profile(workspace: Path | str, active_profile_id: str) -> bool:
    """True when `workspace` resolves to `active_profile_id`."""
    from pcode.profiles import resolve_profile

    try:
        resolved = resolve_profile(Path(workspace))
    except OSError:
        return False
    return resolved.profile.id.upper() == active_profile_id.upper()


def _fallback_sessions(
    project: str | None = None,
    unread_only: bool = False,
    state: SessionStateFilter = "all",
) -> dict[str, Any]:
    """Best-effort session listing when no Pcode.app window is attached."""
    entries = [e for e in discover_hosts() if not e.conductor]
    stopped = [e for e in list_stopped() if not e.conductor]
    project_q = (project or "").strip().lower()
    active_profile_id = _active_conductor_profile_id()
    from pcode.notifications import load_attention
    from pcode.sessions import is_archived, session_root

    sroot = session_root()
    sessions: list[dict[str, Any]] = []
    for entry in (*entries, *stopped):
        if entry.state == "stopped" and is_archived(entry.session_id, sroot):
            continue
        if not _matches_conductor_profile(entry.workspace, active_profile_id):
            continue
        if project_q and project_q not in entry.workspace.lower():
            continue
        activity = (
            "waiting"
            if entry.waiting_for_user
            else ("running" if entry.state == "working" else "idle")
        )
        if entry.outcome in ("failed", "interrupted") and activity == "idle":
            activity = "failed"
        if unread_only and not entry.unseen:
            continue
        sid = entry.session_id or entry.id
        attn = load_attention(sroot, entry.session_id) if entry.session_id else None
        if activity == "idle" and attn is not None:
            activity = "waiting"
        if state != "all" and activity != state:
            continue
        row_data: dict[str, Any] = {
            "session_id": sid,
            "host_id": entry.id,
            "project_path": entry.workspace,
            "project_name": Path(entry.workspace).name or entry.workspace,
            "title": entry.title or "(untitled)",
            "activity": activity,
            "unread": entry.unseen,
            "starred": False,
            "is_open_pane": entry.attached > 0,
            "is_hosted": entry.state != "stopped",
            "turns": entry.turns,
            "outcome": entry.outcome,
            "updated": entry.updated,
        }
        if attn is not None:
            row_data["attention"] = {
                "kind": attn.kind,
                "message": attn.message,
                "question": attn.question,
                "options": list(attn.options),
                "created_at": attn.created_at,
            }
        sessions.append(row_data)
    return {
        "ok": True,
        "source": "hosts_fallback",
        "note": "No Pcode.app window is attached; showing host metadata only.",
        "count": len(sessions),
        "sessions": sessions,
    }


def _fallback_tasks(project: str | None = None, include_done: bool = False) -> dict[str, Any]:
    """Read local board tasks from disk when no Pcode.app window is attached."""
    from pcode.tasks import TaskError, TaskStore

    if not project:
        return {
            "ok": False,
            "error": "Listing tasks across all projects requires an attached Pcode.app window, "
            "or pass a project directory path.",
        }
    path = Path(project).expanduser()
    if not path.is_dir():
        raise ModelRetry(f"Project directory does not exist: {project}")
    active_profile_id = _active_conductor_profile_id()
    if not _matches_conductor_profile(path.resolve(), active_profile_id):
        raise ToolFailed(
            f"Project {project} belongs to a different profile than the active Conductor profile."
        )
    try:
        tasks = TaskStore(path).list(include_done=include_done)
    except (OSError, TaskError) as error:
        raise ToolFailed(f"Could not read tasks for {project}: {error}") from None
    return {
        "ok": True,
        "source": "disk_fallback",
        "project_path": str(path.resolve()),
        "count": len(tasks),
        "tasks": [
            {
                "id": t.id,
                "title": t.title,
                "ready": t.ready,
                "done": t.done,
                "session_id": t.session_id,
            }
            for t in tasks
        ],
    }


class WorkspaceControlCapability(Capability):
    """Pcode.app workspace state inspection & mutations for Conductor."""

    bridge_to_acp: bool = True

    def __init__(
        self,
        workspace_action: WorkspaceAction | None = None,
        context_provider: ContextProvider | None = None,
        *,
        is_worker: bool = False,
    ) -> None:
        self._workspace_action = workspace_action
        self._context_provider = context_provider
        self._is_worker = is_worker
        self._reminded: dict[str, str] = {}

        async def _call_app(action: str, params: dict[str, Any] | None = None) -> dict[str, Any]:
            if self._workspace_action is None:
                return {
                    "ok": False,
                    "detached": True,
                    "error": "Workspace control requires an attached Pcode.app window.",
                }
            result = await self._workspace_action(action, params or {})
            if isinstance(result, dict):
                return result
            return {"ok": False, "error": "Pcode.app did not respond to the workspace action."}

        async def list_workspace_sessions(
            ctx: RunContext,
            project: str | None = None,
            unread_only: bool = False,
            state: SessionStateFilter = "all",
            include_recent: bool = True,
        ) -> dict[str, Any]:
            """List sessions as Pcode.app's sidebar sees them (unread, running, waiting, tasks).

            Args:
                project: Optional project name or path substring filter (e.g. "pcode").
                unread_only: Only return sessions currently marked unread in Pcode.app.
                state: Filter by live activity: all, running, waiting, idle, or failed.
                include_recent: Include closed recent saved sessions (default True).
            """
            params = {
                "project": project or "",
                "unread_only": bool(unread_only),
                "state": state,
                "include_recent": bool(include_recent),
            }
            reply = await _call_app("list_sessions", params)
            if reply.get("detached"):
                return await asyncio.to_thread(_fallback_sessions, project, unread_only, state)
            if reply.get("ok") is False:
                raise ToolFailed(str(reply.get("error") or "Could not list workspace sessions."))
            return reply

        async def get_workspace_context(ctx: RunContext) -> dict[str, Any]:
            """Return Pcode.app's active Conductor scope, focused project/session, and counts."""
            reply = await _call_app("get_context")
            if reply.get("detached"):
                ctx_data = self._context_provider() if self._context_provider else None
                return {
                    "ok": True,
                    "source": "local_context",
                    "context": ctx_data or {},
                }
            if reply.get("ok") is False:
                raise ToolFailed(str(reply.get("error") or "Could not read workspace context."))
            return reply

        async def list_tasks(
            ctx: RunContext,
            project: str | None = None,
            include_done: bool = False,
        ) -> dict[str, Any]:
            """List Kanban board tasks across one project or all known projects.

            Args:
                project: Optional project name or path filter; omit for all projects.
                include_done: Include tasks already marked done (default False).
            """
            reply = await _call_app(
                "list_tasks",
                {"project": project or "", "include_done": bool(include_done)},
            )
            if reply.get("detached"):
                return await asyncio.to_thread(_fallback_tasks, project, include_done)
            if reply.get("ok") is False:
                raise ToolFailed(str(reply.get("error") or "Could not list tasks."))
            return reply

        async def mark_sessions_read(
            ctx: RunContext,
            session_ids: list[str] | None = None,
            all: bool = False,
            project: str | None = None,
            unread: bool = False,
        ) -> dict[str, Any]:
            """Mark sessions read (or unread) in Pcode.app's sidebar.

            Args:
                session_ids: Session IDs or unique prefixes to update.
                all: When True, apply to all matching sessions (optionally filtered by `project`).
                project: Optional project name or path filter when `all=True`.
                unread: Set True to mark unread instead of marking read (default False).
            """
            if _in_worker(ctx):
                raise ToolFailed("mark_sessions_read is only available to Conductor, not workers.")
            cleaned = [s.strip() for s in (session_ids or []) if s and s.strip()]
            if not cleaned and not all:
                raise ModelRetry("Provide session_ids or pass all=True.")
            reply = await _call_app(
                "mark_read",
                {
                    "session_ids": cleaned,
                    "all": bool(all),
                    "project": project or "",
                    "unread": bool(unread),
                },
            )
            if reply.get("ok") is False:
                raise ToolFailed(str(reply.get("error") or "Could not update unread state."))
            return reply

        async def mark_sessions_done(
            ctx: RunContext,
            session_ids: list[str],
            done: bool = True,
            mark_read: bool = True,
            close_pane: bool = False,
        ) -> dict[str, Any]:
            """Mark sessions' linked board tasks done, clear unread, and optionally close panes.

            Board "done" lives on each session's linked task file (`PCodeTask.done`).
            Sessions with no linked board task still have their unread badge cleared (if
            `mark_read=True`) and pane closed (if `close_pane=True`), and are reported in
            `no_linked_task`.

            Args:
                session_ids: Session IDs or unique prefixes to mark done.
                done: True to mark done, False to reopen linked board tasks (default True).
                mark_read: Also mark each session read when `done=True` (default True).
                close_pane: Also close open panes for these sessions (default False).
            """
            if _in_worker(ctx):
                raise ToolFailed("mark_sessions_done is only available to Conductor, not workers.")
            cleaned = [s.strip() for s in session_ids if s and s.strip()]
            if not cleaned:
                raise ModelRetry("Provide at least one session_id.")
            reply = await _call_app(
                "mark_done",
                {
                    "session_ids": cleaned,
                    "done": bool(done),
                    "mark_read": bool(mark_read),
                    "close_pane": bool(close_pane),
                },
            )
            if reply.get("ok") is False:
                raise ToolFailed(str(reply.get("error") or "Could not mark sessions done."))
            return reply

        async def star_sessions(
            ctx: RunContext,
            session_ids: list[str],
            starred: bool = True,
        ) -> dict[str, Any]:
            """Star or unstar sessions in Pcode.app's sidebar.

            Args:
                session_ids: Session IDs or unique prefixes.
                starred: True to star, False to unstar (default True).
            """
            if _in_worker(ctx):
                raise ToolFailed("star_sessions is only available to Conductor, not workers.")
            cleaned = [s.strip() for s in session_ids if s and s.strip()]
            if not cleaned:
                raise ModelRetry("Provide at least one session_id.")
            reply = await _call_app(
                "star_sessions",
                {"session_ids": cleaned, "starred": bool(starred)},
            )
            if reply.get("ok") is False:
                raise ToolFailed(str(reply.get("error") or "Could not update starred sessions."))
            return reply

        async def close_workspace_panes(
            ctx: RunContext,
            session_ids: list[str],
            stop_idle_host: bool = False,
        ) -> dict[str, Any]:
            """Close open session panes in Pcode.app (and optionally stop idle hosts).

            Args:
                session_ids: Session IDs or unique prefixes of open panes to close.
                stop_idle_host: If True, also stop the session's host when idle.
            """
            if _in_worker(ctx):
                raise ToolFailed(
                    "close_workspace_panes is only available to Conductor, not workers."
                )
            cleaned = [s.strip() for s in session_ids if s and s.strip()]
            if not cleaned:
                raise ModelRetry("Provide at least one session_id.")
            reply = await _call_app(
                "close_panes",
                {"session_ids": cleaned, "stop_idle_host": bool(stop_idle_host)},
            )
            if reply.get("ok") is False:
                raise ToolFailed(str(reply.get("error") or "Could not close panes."))
            return reply

        async def open_session(
            ctx: RunContext,
            session_id: str,
            dismiss_conductor: bool = False,
        ) -> dict[str, Any]:
            """Open and select a session in Pcode.app's main window.

            Args:
                session_id: Session ID or unique prefix to focus/open.
                dismiss_conductor: Hide the Conductor overlay after opening (default False).
            """
            if _in_worker(ctx):
                raise ToolFailed("open_session is only available to Conductor, not workers.")
            selector = session_id.strip()
            if not selector:
                raise ModelRetry("Provide a session_id.")
            reply = await _call_app(
                "open_session",
                {"session_id": selector, "dismiss_conductor": bool(dismiss_conductor)},
            )
            if reply.get("ok") is False:
                raise ToolFailed(str(reply.get("error") or "Could not open session."))
            return reply

        async def update_task(
            ctx: RunContext,
            project: str,
            task_id: str,
            done: bool | None = None,
            ready: bool | None = None,
        ) -> dict[str, Any]:
            """Mark a Kanban board task done/reopened or ready/backlog.

            Args:
                project: Project name or directory path owning the task.
                task_id: Task ID.
                done: Set True to mark done, False to reopen, or omit to leave unchanged.
                ready: Set True to move to Ready, False for Backlog, or omit to leave unchanged.
            """
            if _in_worker(ctx):
                raise ToolFailed("update_task is only available to Conductor, not workers.")
            if done is None and ready is None:
                raise ModelRetry("Specify at least one of done or ready.")
            params: dict[str, Any] = {"project": project.strip(), "task_id": task_id.strip()}
            if done is not None:
                params["done"] = bool(done)
            if ready is not None:
                params["ready"] = bool(ready)
            reply = await _call_app("update_task", params)
            if reply.get("ok") is False:
                raise ToolFailed(str(reply.get("error") or "Could not update task."))
            return reply

        read_tools = [
            Tool(list_workspace_sessions, takes_ctx=True),
            Tool(get_workspace_context, takes_ctx=True),
            Tool(list_tasks, takes_ctx=True),
        ]
        parent_tools = [
            *read_tools,
            Tool(mark_sessions_read, takes_ctx=True),
            Tool(mark_sessions_done, takes_ctx=True),
            Tool(star_sessions, takes_ctx=True),
            Tool(close_workspace_panes, takes_ctx=True),
            Tool(open_session, takes_ctx=True),
            Tool(update_task, takes_ctx=True),
        ]

        def _instructions(ctx: RunContext) -> str | None:
            if is_worker or _in_worker(ctx):
                return WORKER_INSTRUCTIONS
            return None

        super().__init__(
            id="conductor_workspace",
            tools=read_tools if is_worker else parent_tools,
            instructions=_instructions,
        )

    async def prepare_tools(
        self,
        ctx: RunContext,
        tool_defs: list[ToolDefinition],
    ) -> list[ToolDefinition]:
        if self._is_worker or _in_worker(ctx):
            return [td for td in tool_defs if td.name not in PARENT_ONLY_TOOLS]
        return tool_defs

    async def before_model_request(self, ctx: RunContext, request_context):
        if self._is_worker or _in_worker(ctx) or _is_aside(ctx) or self._context_provider is None:
            return request_context
        run_id = getattr(ctx, "run_id", None) or ""
        if run_id and self._reminded.get(run_id):
            return request_context
        req = run_request(ctx, request_context)
        from pcode.antigravity import PROVIDER_CONTINUATION_PROMPT
        from pcode.live import CANCELLED_MARKER, UNANSWERED_MARKER

        markers = (CANCELLED_MARKER, UNANSWERED_MARKER)
        marker = max(
            (
                i
                for i, part in enumerate(req.parts)
                if isinstance(part, UserPromptPart) and part.content in markers
            ),
            default=-1,
        )
        tail = req.parts[marker + 1 :]
        if any(isinstance(part, ToolReturnPart) for part in tail):
            return request_context
        real_prompts = [
            part
            for part in tail
            if isinstance(part, UserPromptPart)
            and not (
                isinstance(part.content, str)
                and part.content.strip() == PROVIDER_CONTINUATION_PROMPT
            )
        ]
        if not real_prompts:
            return request_context
        note = _format_conductor_context(self._context_provider())
        if not note:
            return request_context
        already = any(
            isinstance(part, UserPromptPart)
            and isinstance(part.content, str)
            and "<conductor-context>" in part.content
            for part in tail
        )
        if not already:
            req.parts = [*req.parts, UserPromptPart(content=note)]
        if run_id:
            self._reminded[run_id] = "1"
            if len(self._reminded) > 32:
                self._reminded.pop(next(iter(self._reminded)))
        return request_context


def conductor_state_dir(profile_id: str | None = None) -> Path:
    """Dedicated workspace directory for Conductor's host (never a project repo or ~).

    The Default profile uses `<state>/pcode/conductor`; non-default profiles get
    isolated subdirectories under `<state>/pcode/conductor/profiles/<uuid>` so
    Conductor session history and `/resume` stay separated per profile.
    """
    import os
    import re

    from pcode.profiles import DEFAULT_PROFILE_ID

    state = Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local" / "state").expanduser()
    base = state / "pcode" / "conductor"
    cleaned = (profile_id or "").strip()
    if (
        cleaned
        and cleaned.upper() != DEFAULT_PROFILE_ID.upper()
        and re.fullmatch(r"[A-Za-z0-9_-]{1,64}", cleaned)
    ):
        directory = base / "profiles" / cleaned.lower()
    else:
        directory = base
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    return directory


def load_conductor_extensions(
    workspace: Path,
    ui,
    *,
    session_dir: Path | None = None,
    context_provider: ContextProvider | None = None,
):
    """Load Conductor-safe bundled extensions (`conductor`, `session_history`) + workspace tools."""
    from pcode.ext import BUNDLED_DIR, Extension, LoadedExtensions, load_extension

    loaded = LoadedExtensions()
    for name in ("conductor", "session_history"):
        path = BUNDLED_DIR / f"{name}.py"
        if not path.is_file():
            continue
        ext = Extension(name, path, "bundled")
        load_extension(
            ext,
            workspace,
            ui,
            off=set(),
            on={name},
            session_dir=session_dir,
        )
        loaded.extensions.append(ext)
    ws_ext = Extension("conductor_workspace", Path(__file__), "bundled")
    ws_ext.workspace = workspace.resolve()
    ws_ext.session_dir = session_dir
    ws_ext.ui = ui
    ws_ext.capabilities.append(
        WorkspaceControlCapability(
            workspace_action=ui._workspace_action,
            context_provider=context_provider,
            is_worker=False,
        )
    )
    loaded.extensions.append(ws_ext)
    return loaded


def format_context_json(context: dict[str, Any] | None) -> str:
    """Compact JSON serializer used in tests and diagnostics."""
    return json.dumps(context or {}, sort_keys=True)
