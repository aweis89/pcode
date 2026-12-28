"""Conductor-only tools for inspecting and settling shared session memories."""

from __future__ import annotations

import asyncio
import os
from typing import Any, Literal

from pydantic_ai import ModelRetry, RunContext, Tool
from pydantic_ai.exceptions import ToolFailed

from pcode import memory as memories
from pcode.preferences import load_preferences
from pcode.profiles import (
    DEFAULT_PROFILE_ID,
    PROFILE_ID_ENV,
    Profile,
    is_valid_profile_id,
    load_profiles,
)
from pcode.tasks import TASK_ID_RE

MEMORY_PARENT_ONLY_TOOLS = frozenset(
    {
        "approve_memory",
        "decline_memory",
        "edit_memory",
        "delete_memory",
    }
)


def _active_memory_profile() -> tuple[str, Profile | None]:
    """Resolve the active Conductor profile, failing closed if a named profile is missing."""
    cfg = load_profiles()
    env_id = os.environ.get(PROFILE_ID_ENV, "").strip()
    if env_id:
        matched = cfg.profile(env_id)
        return (matched.id.upper(), matched) if matched is not None else (env_id.upper(), None)
    pref_id = str(load_preferences().get("conductor_profile") or "").strip()
    raw = pref_id or DEFAULT_PROFILE_ID
    matched = cfg.profile(raw)
    return (matched.id.upper(), matched) if matched is not None else (raw.upper(), None)


def _conductor_memory_stores(
    active_profile_id: str, profile: Profile | None
) -> list[tuple[str, memories.MemoryStore]]:
    """Memory stores belonging to `profile` (its global store + matching projects)."""
    from pcode.conductor_tools import _matches_conductor_profile

    if profile is None or not is_valid_profile_id(profile.id):
        return []
    root = memories.memory_root()
    stores: list[tuple[str, memories.MemoryStore]] = []
    global_name = f"profile-{profile.id.lower()}" if profile.own_memory else "global"
    global_dir = root / global_name
    if global_dir.is_dir() and not global_dir.is_symlink():
        stores.append(("global", memories.MemoryStore(global_dir)))
    try:
        folders = sorted(
            path
            for path in root.iterdir()
            if path.is_dir() and not path.is_symlink() and path.name.startswith("project-")
        )
    except OSError:
        folders = []
    is_default = profile.id.upper() == DEFAULT_PROFILE_ID.upper()
    for folder in folders:
        marker = folder / ".project"
        try:
            project = "" if marker.is_symlink() else marker.read_text(encoding="utf-8").strip()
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
    memory_id: str, active_profile_id: str, profile: Profile | None
) -> tuple[str, memories.MemoryStore]:
    """Find `memory_id` within stores belonging to `profile`."""
    if not TASK_ID_RE.match(memory_id):
        raise memories.MemoryStoreError(f"Invalid memory id: {memory_id!r}")
    for scope, store in _conductor_memory_stores(active_profile_id, profile):
        path = store._path(memory_id)
        if path.is_file() and not path.is_symlink():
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


def _safe_meta(value: str) -> tuple[str, str]:
    if not value:
        return "", ""
    reason = memories.problem(value)
    if reason:
        return "", reason
    return value, ""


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

    def _load() -> dict[str, Any]:
        active_profile_id, profile = _active_memory_profile()
        stores = _conductor_memory_stores(active_profile_id, profile)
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
                safe_source_project, sp_flagged = _safe_meta(entry.source_project)
                safe_source_session, ss_flagged = _safe_meta(entry.source_session)
                if project_needle:
                    hay = f"{store.project}\n{safe_source_project}".casefold()
                    if project_needle not in hay:
                        continue
                if entry.status in counts:
                    counts[entry.status] += 1
                if status != "all" and entry.status != status:
                    continue
                title, body, flagged = _safe_fields(entry)
                combined_flag = flagged or sp_flagged or ss_flagged
                if query_needle:
                    hay = f"{entry.id}\n{title}\n{body}".casefold()
                    if query_needle not in hay:
                        continue
                row = entry.to_dict()
                row["title"] = title
                row["body"] = body
                if safe_source_session:
                    row["source_session"] = safe_source_session
                else:
                    row.pop("source_session", None)
                if safe_source_project:
                    row["source_project"] = safe_source_project
                else:
                    row.pop("source_project", None)
                row["scope"] = store_scope
                if store.project:
                    row["project"] = store.project
                if combined_flag:
                    row["flagged"] = combined_flag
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
    from pcode.conductor_tools import _in_worker

    if _in_worker(ctx):
        raise ToolFailed("decline_memory is only available to Conductor, not workers.")
    cleaned = id.strip().lower()
    if not cleaned:
        raise ModelRetry("Provide the memory request ID to decline.")

    def _decline() -> dict[str, Any]:
        active_profile_id, profile = _active_memory_profile()
        scope, store = _find_conductor_memory(cleaned, active_profile_id, profile)
        entry = store.decline(cleaned)
        title, _, flagged = _safe_fields(entry)
        result: dict[str, Any] = {
            "ok": True,
            "id": entry.id,
            "title": title,
            "status": entry.status,
            "scope": scope,
            "revision": store.revision(entry.id),
        }
        if flagged:
            result["flagged"] = flagged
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
    from pcode.conductor_tools import _in_worker

    if _in_worker(ctx):
        raise ToolFailed("approve_memory is only available to Conductor, not workers.")
    cleaned = id.strip().lower()
    if not cleaned:
        raise ModelRetry("Provide the memory request ID to approve.")

    def _approve() -> dict[str, Any]:
        active_profile_id, profile = _active_memory_profile()
        scope, store = _find_conductor_memory(cleaned, active_profile_id, profile)
        req_action = store._pending(cleaned).action
        changed = store.approve(cleaned)
        title, _, flagged = _safe_fields(changed)
        result: dict[str, Any] = {
            "ok": True,
            "id": changed.id,
            "request_id": cleaned,
            "action": req_action,
            "title": title,
            "scope": scope,
            "revision": store.revision(changed.id),
        }
        if flagged:
            result["flagged"] = flagged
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
    from pcode.conductor_tools import _in_worker

    if _in_worker(ctx):
        raise ToolFailed("edit_memory is only available to Conductor, not workers.")
    cleaned = id.strip().lower()
    if not cleaned:
        raise ModelRetry("Provide the memory ID to edit.")
    if title is None and body is None:
        raise ModelRetry("Provide at least one of `title` or `body` to edit.")

    def _edit() -> dict[str, Any]:
        active_profile_id, profile = _active_memory_profile()
        scope, store = _find_conductor_memory(cleaned, active_profile_id, profile)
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
    from pcode.conductor_tools import _in_worker

    if _in_worker(ctx):
        raise ToolFailed("delete_memory is only available to Conductor, not workers.")
    cleaned = id.strip().lower()
    if not cleaned:
        raise ModelRetry("Provide the memory ID to delete.")

    def _delete() -> dict[str, Any]:
        active_profile_id, profile = _active_memory_profile()
        scope, store = _find_conductor_memory(cleaned, active_profile_id, profile)
        entry = store.delete(cleaned)
        title, _, flagged = _safe_fields(entry)
        result: dict[str, Any] = {
            "ok": True,
            "deleted": entry.id,
            "title": title,
            "status": entry.status,
            "scope": scope,
            "revision": store.revision(entry.id),
        }
        if flagged:
            result["flagged"] = flagged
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
