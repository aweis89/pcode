"""What a session runs on and with, as the phone app reads and sets it.

Before one starts, `start_options` says what it would get in a project on a model, as
Pcode.app's composer shows for a running one. `tune` changes the model of a running one.
"""

from __future__ import annotations

import asyncio
from pathlib import Path
from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from pcode.host_protocol import HostEntry

# Switching to a model builds its agent, which can mean a first import of its SDK.
TUNE_SECONDS = 60.0


async def start_options(project: str, model: str = "") -> dict:
    """What a new session in `project` starts with: `{"model", "effort", "context": {...}}`.

    `model` is the one asked for, or the project's when that is empty ("" if it has none), and
    `effort` what it runs at ("" when it takes none, or isn't known yet). `context` is the
    range of its context limit in tokens and the one it gets, or None when the size of the
    model's window isn't known.
    """
    from pcode.context_limit import default_limit, new_session_limit
    from pcode.model_metadata import refresh_context
    from pcode.preferences import (
        MIN_AUTO_COMPACT_TOKENS,
        default_session_model,
        default_startup_model,
        effort_for,
        effort_setting,
        load_preferences,
    )

    # Windows are looked up in memory, and this process runs no model that would load them.
    await refresh_context("any")

    def read() -> dict:
        workspace = Path(project)
        saved = load_preferences(workspace=workspace)
        choice = model or default_startup_model(saved) or ""
        lead = _lead(choice)
        if not model and not lead:
            # Its team is gone, so a session starts on the plain model.
            choice = lead = default_session_model(saved) or ""
        window = _window(workspace, lead)
        context = None
        if window is not None and window > MIN_AUTO_COMPACT_TOKENS:
            context = {
                "limit": new_session_limit(window, default_limit(workspace)),
                "minimum": MIN_AUTO_COMPACT_TOKENS,
                "maximum": window,
            }
        effort = (effort_for(lead, workspace) or "default") if effort_setting(lead) else ""
        return {"model": choice, "effort": effort, "context": context}

    return await asyncio.to_thread(read)


def _lead(choice: str) -> str:
    """The model that answers: a team's lead, or "" for a team that is gone."""
    from pcode.teams import is_team_spec, resolve_team

    if not is_team_spec(choice):
        return choice
    try:
        return resolve_team(choice).lead
    except ValueError:
        return ""


def _window(workspace: Path, model: str) -> int | None:
    from pcode.auto_model import is_auto, model_order
    from pcode.model_metadata import context_window
    from pcode.models import active_providers

    if is_auto(model):
        # Which one it picks isn't known yet. A limit over that one's window is its window.
        windows = [context_window(name) for name in model_order(active_providers(None), workspace)]
        return max((window for window in windows if window), default=None)
    return context_window(model) if model else None


def start_problem(message: dict) -> str:
    """Why the options of a phone's "start" can't be used, or ""."""
    from pcode.preferences import MIN_AUTO_COMPACT_TOKENS

    limit = message.get("context_limit")
    if limit is not None and (type(limit) is not int or limit < MIN_AUTO_COMPACT_TOKENS):
        return "That is not a context limit pcode can use."
    return ""


async def limit_context(entry: HostEntry, tokens: int) -> str:
    """Give a session a context limit of its own; why it did not work, or ""."""
    from pcode.remote import HostError, request_host
    from pcode.rpc import RemoteError

    try:
        await request_host(entry, "set_context_limit", tokens)
        state = (await request_host(entry, "peek"))["context_limit"]
    except (HostError, RemoteError, OSError) as error:
        return f"Could not set the context limit: {error}"
    # None while the model's window isn't known. The session has the limit all the same.
    if state is not None and state["limit"] != min(tokens, state["maximum"]):
        return "Could not set the context limit."
    return ""


def validate_tune(model: str = "", effort: str = "") -> str:
    """Why `model` or `effort` cannot be sent to a host, or ""."""
    from pcode.preferences import EFFORTS
    from pcode.teams import is_team_spec, list_teams

    # They become a command line, so nothing else may come along.
    if len(model.split()) > 1 or model.startswith("-") or (effort and effort not in EFFORTS):
        return "That is not a model or effort pcode knows."
    if is_team_spec(model) and model not in {team.spec for team in list_teams().values()}:
        return f"There is no {model} on your Mac any more."
    return ""


async def tune(entry: HostEntry, model: str = "", effort: str = "") -> str:
    """Change a session's model, effort or both; why it did not work, or ""."""
    from pcode.auto_model import is_auto
    from pcode.remote import request_host
    from pcode.teams import is_team_spec

    if problem := validate_tune(model, effort):
        return problem
    refused = "This session is busy with something else. Try again in a moment."
    if model:
        if not await request_host(entry, "run", f"/model {model}", timeout=TUNE_SECONDS):
            return refused
        now = (await request_host(entry, "peek"))["model"]
        if now != model and not (is_auto(model) or is_team_spec(model)):
            return f"Could not switch to {model}, so this session stays on {now}."
    if effort:
        if not await request_host(entry, "run", f"/effort {effort}", timeout=TUNE_SECONDS):
            return refused
        now = (await request_host(entry, "peek"))["effort"]
        if now != effort:
            return f"Could not set the effort to {effort}; it is {now}."
    return ""
