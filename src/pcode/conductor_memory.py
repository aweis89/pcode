"""Conductor-only tools for inspecting and settling shared session memories."""

from __future__ import annotations

import asyncio
from typing import Any, Literal

from pydantic_ai import ModelRetry, RunContext, Tool
from pydantic_ai.exceptions import ToolFailed

from pcode import memory as memories
from pcode.profiles import DEFAULT_PROFILE_ID, load_profiles

MEMORY_PARENT_ONLY_TOOLS = frozenset(
    {
        "approve_memory",
        "decline_memory",
        "edit_memory",
        "delete_memory",
    }
)


def _conductor_memory_stores(active_profile_id: str) -> list[tuple[str, memories.MemoryStore]]:
    """Memory stores belonging to `active_profile_id` (its global store + matching projects)."""
    from pcode.conductor_tools import _matches_conductor_profile

    cfg = load_profiles()
    profile = cfg.profile(active_profile_id)
    if profile is None:
        return []
    root = memories.memory_root()
    stores: list[tuple[str, memories.MemoryStore]] = []
    global_name = f"profile-{profile.id.lower()}" if profile.own_memory else "global"
    global_dir = root / global_name
    if global_dir.is_dir():
        stores.append(("global", memories.MemoryStore(global_dir)))
    try:
        folders = sorted(
            path for path in root.iterdir() if path.is_dir() and path.name.startswith("project-")
        )
    except OSError:
        folders = []
    is_default = profile.id.upper() == DEFAULT_PROFILE_ID.upper()
    for folder in folders:
        try:
            project = (folder / ".project").read_text(encoding="utf-8").strip()
        except OSError:
            project = ""
        if project:
            if not _matches_conductor_profile(project, active_profile_id):
                continue
        elif not is_default:
            continue
        stores.append(("project", memories.MemoryStore(folder, project=project)))
    return stores


def _find_conductor_memory(
    memory_id: str, active_profile_id: str
) -> tuple[str, memories.MemoryStore]:
    """Find `memory_id` within stores belonging to `active_profile_id`."""
    for scope, store in _conductor_memory_stores(active_profile_id):
        if store._path(memory_id).is_file():
            return scope, store
    raise memories.MemoryStoreError(f"No memory {memory_id!r} in the active Conductor profile.")


async def _run_memory_store(fn):
    try:
        return await asyncio.to_thread(fn)
    except memories.MemoryStoreError as error:
        raise ModelRetry(str(error)) from None
    except OSError as error:
        raise ToolFailed(f"Could not access memory store: {error}") from None


def _safe_fields(entry: memories.Memory) -> tuple[str, str, str]:
    reason = memories.problem(f"{entry.title}\n{entry.body}")
    if reason:
        return f"[hidden: {reason}]", "", reason
    return entry.title, entry.body, ""


async def list_memories(
    ctx: RunContext,
    status: Literal["all", "pending", "active", "declined"] = "all",
    scope: Literal["all", "global", "project"] = "all",
    project: str = "",
    query: str = "",
) -> dict[str, Any]:
    """List shared session memories and pending requests for the active profile.

    Args:
        status: Filter by `pending`, `active`, `declined`, or `all` (default `all`).
        scope: Filter by `global`, `project`, or `all` (default `all`).
        project: Optional project name or path substring filter (matches project scope
            or `source_project`).
        query: Optional case-insensitive filter on ID, title, or body.
    """
    from pcode.conductor_tools import _active_conductor_profile_id

    def _load() -> dict[str, Any]:
        active_profile_id = _active_conductor_profile_id()
        stores = _conductor_memory_stores(active_profile_id)
        project_needle = project.strip().casefold()
        query_needle = query.strip().casefold()
        counts = {"pending": 0, "active": 0, "declined": 0}
        items: list[dict[str, Any]] = []

        for store_scope, store in stores:
            if scope != "all" and store_scope != scope:
                continue
            all_entries = store.list()
            by_id = {entry.id: entry for entry in all_entries}
            for entry in all_entries:
                if project_needle:
                    hay = f"{store.project}\n{entry.source_project}".casefold()
                    if project_needle not in hay:
                        continue
                if entry.status in counts:
                    counts[entry.status] += 1
                if status != "all" and entry.status != status:
                    continue
                title, body, flagged = _safe_fields(entry)
                if query_needle:
                    hay = f"{entry.id}\n{title}\n{body}".casefold()
                    if query_needle not in hay:
                        continue
                row = entry.to_dict()
                row["title"] = title
                row["body"] = body
                row["scope"] = store_scope
                if store.project:
                    row["project"] = store.project
                if flagged:
                    row["flagged"] = flagged
                if entry.target and (target := by_id.get(entry.target)) is not None:
                    t_title, t_body, t_flagged = _safe_fields(target)
                    target_row: dict[str, Any] = {
                        "id": target.id,
                        "title": t_title,
                        "body": t_body,
                        "status": target.status,
                    }
                    if t_flagged:
                        target_row["flagged"] = t_flagged
                    row["target_entry"] = target_row
                items.append(row)

        items.sort(key=lambda item: (item.get("updated_at", ""), item["id"]), reverse=True)
        return {
            "ok": True,
            "profile_id": active_profile_id,
            "counts": counts,
            "memories": items,
        }

    return await _run_memory_store(_load)


async def decline_memory(ctx: RunContext, id: str) -> dict[str, Any]:
    """Decline a pending memory request so agents will not ask for it again.

    Use this during review to clear clearly stale, duplicate, or no-longer-needed
    requests. Undo history is kept automatically.

    Args:
        id: ID of the pending memory request to decline.
    """
    from pcode.conductor_tools import _active_conductor_profile_id, _in_worker

    if _in_worker(ctx):
        raise ToolFailed("decline_memory is only available to Conductor, not workers.")
    cleaned = id.strip().lower()
    if not cleaned:
        raise ModelRetry("Provide the memory request ID to decline.")

    def _decline() -> dict[str, Any]:
        active_profile_id = _active_conductor_profile_id()
        scope, store = _find_conductor_memory(cleaned, active_profile_id)
        entry = store.decline(cleaned)
        result: dict[str, Any] = {
            "ok": True,
            "id": entry.id,
            "title": entry.title,
            "status": entry.status,
            "scope": scope,
            "revision": store.revision(entry.id),
        }
        if store.project:
            result["project"] = store.project
        return result

    return await _run_memory_store(_decline)


async def approve_memory(ctx: RunContext, id: str) -> dict[str, Any]:
    """Approve a pending memory request (adds, updates, or removes the entry).

    Only approve when the user asks or confirms; during an initial review, decline
    obviously stale or duplicate requests and ask before approving the rest.

    Args:
        id: ID of the pending memory request to approve.
    """
    from pcode.conductor_tools import _active_conductor_profile_id, _in_worker

    if _in_worker(ctx):
        raise ToolFailed("approve_memory is only available to Conductor, not workers.")
    cleaned = id.strip().lower()
    if not cleaned:
        raise ModelRetry("Provide the memory request ID to approve.")

    def _approve() -> dict[str, Any]:
        active_profile_id = _active_conductor_profile_id()
        scope, store = _find_conductor_memory(cleaned, active_profile_id)
        pending = {entry.id: entry for entry in store.list("pending")}
        req = pending.get(cleaned)
        changed = store.approve(cleaned)
        result: dict[str, Any] = {
            "ok": True,
            "id": changed.id,
            "request_id": cleaned,
            "action": req.action if req else "add",
            "title": changed.title,
            "scope": scope,
            "revision": store.revision(changed.id),
        }
        if store.project:
            result["project"] = store.project
        return result

    return await _run_memory_store(_approve)


async def edit_memory(
    ctx: RunContext,
    id: str,
    title: str | None = None,
    body: str | None = None,
) -> dict[str, Any]:
    """Edit the title and/or body of an active memory or pending request.

    Args:
        id: ID of the memory entry to edit.
        title: Replacement one-line title (omit to keep current).
        body: Replacement body text (omit to keep current).
    """
    from pcode.conductor_tools import _active_conductor_profile_id, _in_worker

    if _in_worker(ctx):
        raise ToolFailed("edit_memory is only available to Conductor, not workers.")
    cleaned = id.strip().lower()
    if not cleaned:
        raise ModelRetry("Provide the memory ID to edit.")
    if title is None and body is None:
        raise ModelRetry("Provide at least one of `title` or `body` to edit.")

    def _edit() -> dict[str, Any]:
        active_profile_id = _active_conductor_profile_id()
        scope, store = _find_conductor_memory(cleaned, active_profile_id)
        entry = store.edit(cleaned, title=title, body=body)
        result: dict[str, Any] = {
            "ok": True,
            "id": entry.id,
            "title": entry.title,
            "body": entry.body,
            "status": entry.status,
            "scope": scope,
            "revision": store.revision(entry.id),
        }
        if store.project:
            result["project"] = store.project
        return result

    return await _run_memory_store(_edit)


async def delete_memory(ctx: RunContext, id: str) -> dict[str, Any]:
    """Delete an active, pending, or declined memory entry (keeps undo history).

    Args:
        id: ID of the memory entry to delete.
    """
    from pcode.conductor_tools import _active_conductor_profile_id, _in_worker

    if _in_worker(ctx):
        raise ToolFailed("delete_memory is only available to Conductor, not workers.")
    cleaned = id.strip().lower()
    if not cleaned:
        raise ModelRetry("Provide the memory ID to delete.")

    def _delete() -> dict[str, Any]:
        active_profile_id = _active_conductor_profile_id()
        scope, store = _find_conductor_memory(cleaned, active_profile_id)
        entry = store.delete(cleaned)
        result: dict[str, Any] = {
            "ok": True,
            "deleted": entry.id,
            "title": entry.title,
            "status": entry.status,
            "scope": scope,
            "revision": store.revision(entry.id),
        }
        if store.project:
            result["project"] = store.project
        return result

    return await _run_memory_store(_delete)


def memory_read_tools() -> list[Tool]:
    return [Tool(list_memories, takes_ctx=True)]


def memory_parent_tools() -> list[Tool]:
    return [
        Tool(decline_memory, takes_ctx=True),
        Tool(approve_memory, takes_ctx=True),
        Tool(edit_memory, takes_ctx=True),
        Tool(delete_memory, takes_ctx=True),
    ]
