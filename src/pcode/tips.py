"""Capability tips: what a new session's empty status row says pcode can do.

A session with no name and no finished turn has nothing to put above its
editor, so that row rotates through these instead. Each tip is one line, with
commands and keys in backticks. A tip tied to a feature has two wordings: what
to ask for when the feature is on, and how to turn it on when it is off.
"""

from __future__ import annotations

import re
from collections.abc import Collection, Mapping
from dataclasses import dataclass


@dataclass(frozen=True)
class Tip:
    """One tip. `feature` names the state that picks between `on` and `off`.

    Either wording may be empty: a feature whose `on` state is only status
    (the sandbox) says nothing once it is on. A tip with no `feature` always
    shows `on`.
    """

    on: str
    off: str = ""
    feature: str = ""


# Ordered so the wordings alternate between things to ask for and things to
# type, and features that may be off are spread out rather than bunched.
TIPS: tuple[Tip, ...] = (
    Tip("Ask me to spin up sub-agents, even on other providers' models"),
    Tip("Want a second opinion? `/btw $` then Tab asks another model"),
    Tip(
        "Ask me to test a page: I can drive your browser",
        "Run `/browser` to open a browser I can drive",
        "browser",
    ),
    Tip("Ask what we decided last week: I can search your past sessions"),
    Tip("`/btw` asks a side question without interrupting the turn"),
    Tip(
        "Ask me to check on, question or steer your other sessions",
        "Run `/extensions on conductor` to let me steer your other sessions",
        "conductor",
    ),
    Tip("Add `$provider:model` or `+high` to a prompt to switch model for one turn"),
    Tip(
        "On a hard call I can consult your advisor model",
        "Run `/advisor` to give me a stronger model to consult",
        "advisor",
    ),
    Tip("Slow commands become background jobs and wake me when they finish"),
    Tip("`/fork` races another approach in a worktree of its own"),
    Tip(
        "",
        "`/subagents MODEL ...` picks which models my sub-agents can use",
        "subagents",
    ),
    Tip("Ask me to push, watch CI and fix what fails"),
    Tip("`/tree` rewinds to an earlier prompt and branches from there"),
    Tip(
        "`/manager` makes me a coordinator that reviews each worker's diff",
        "Run `/extensions on manager` for large multi-part tasks",
        "manager",
    ),
    Tip("`/diffs` reviews my changes and sends your line notes back to me"),
    Tip(
        "",
        "Run `/config set worktree on` to give every session its own branch",
        "worktree",
    ),
    Tip("Start a line with `!` to run a shell command yourself"),
    Tip("`/tools` shows every tool call's exact input and full output"),
    Tip("", "Run `/sandbox on` to fence in my shell commands and file writes", "sandbox"),
    Tip("`/model` and `/effort` switch model or reasoning effort mid-turn"),
    Tip("`/reflect` turns this session's friction into AGENTS.md updates"),
    Tip("`/memory` shows what earlier sessions learned here"),
    Tip("", "Run `/mcp` to connect your MCP servers", "mcp"),
    Tip("Ask me to write a pcode extension; `/reload` loads it live"),
)

_COMMAND = re.compile(r"`(/[\w:-]+)")


def capability_tips(features: Mapping[str, bool | None], commands: Collection[str]) -> list[str]:
    """The tips to rotate, worded for what is on and off in this session.

    `features` maps a feature to whether it is on; one that is missing or None
    cannot be turned on from here (an extension that is not installed), so its
    tip is left out. A tip naming a slash command not among `commands` is left
    out too: it would tell the user to type something that does nothing.
    """
    tips = []
    for tip in TIPS:
        if tip.feature:
            state = features.get(tip.feature)
            if state is None:
                continue
            text = tip.on if state else tip.off
        else:
            text = tip.on
        if text and all(name in commands for name in _COMMAND.findall(text)):
            tips.append(text)
    return tips


def tip_fragments(text: str, style: str, code_style: str) -> list[tuple[str, str]]:
    """A tip as styled fragments, its backticked commands and keys in `code_style`."""
    return [
        (code_style if index % 2 else style, part)
        for index, part in enumerate(text.split("`"))
        if part
    ]
