"""Agent tool for notifying the user when attention is needed.

`notify_user` is non-blocking and always available across repos. It writes a
per-session `attention.json` (for `question`, `blocked`, and `incomplete`) and
a live event file that Pcode.app surfaces as an in-app clickable toast (when
focused) or native macOS notification (when in the background). Starting the
next turn in the session clears any prior attention flag automatically.
"""

from __future__ import annotations

import asyncio
from typing import Literal

from pydantic_ai import ModelRetry, RunContext, Tool
from pydantic_ai.capabilities import Capability
from pydantic_ai.exceptions import ToolFailed

from pcode import notifications as notif
from pcode.conversation_ids import base_conversation

INSTRUCTIONS = """\
Know when to file a Backlog task vs notify the user:
- Unrelated bugs, follow-up cleanups, or side discoveries that do not block the \
current task: file them with `task_create` (Backlog) and keep going — do not \
call `notify_user`.
- When you cannot finish the task asked of you, cannot satisfy a rule in \
`AGENTS.md` (e.g. could not merge, push, or run required checks), hit a blocker, \
or need information/a decision from the user to proceed: call `notify_user`:
  - `kind="question"`: you need a decision, preference, or answer; include the \
specific `question` and 2-4 concise suggested answers in `options` for one-click \
selection when clear choices exist.
  - `kind="blocked"`: hit an external wall (missing credentials, permissions, \
broken environment).
  - `kind="incomplete"`: finished part of the request or could not satisfy a \
project rule.
  - `kind="info"`: notable heads-up that does not require action.
Do not call `notify_user` for routine completed work."""


def _is_side(ctx: RunContext) -> bool:
    """Side questions (`/btw`) and workers must not speak for the main session."""
    from pcode.aside_guard import AsideGuard

    if getattr(getattr(ctx, "agent", None), "name", None) == "worker":
        return True
    capabilities = getattr(ctx, "capabilities", None) or {}
    return any(isinstance(c, AsideGuard) for c in capabilities.values())


def _session_title(session_dir, session_id: str) -> str:
    if not session_id:
        return ""
    from pcode.sessions import SessionError, first_prompt, read_info

    try:
        info = read_info(session_dir / session_id)
        return info.name or info.title or first_prompt(info, session_dir) or ""
    except SessionError, OSError, ValueError:
        return ""


def setup(pcode) -> None:
    if pcode.is_worker:
        return
    pcode.bridge_to_acp = True
    workspace = str(pcode.workspace)
    session_dir = pcode.session_dir

    async def notify_user(
        ctx: RunContext,
        message: str,
        kind: Literal["question", "blocked", "incomplete", "info"] = "question",
        question: str = "",
        options: list[str] | None = None,
    ) -> str:
        """Notify the user when you need their input, are blocked, or couldn't finish cleanly.

        Non-blocking: records the attention flag, delivers a desktop or in-app
        notification, and lets you wrap up your turn cleanly so the user can reply.

        Args:
            message: Concise one-line summary shown in the notification, sidebar, and Inbox.
            kind: `question` (need a decision or answer), `blocked` (external blocker),
                `incomplete` (could not finish the request or an AGENTS.md rule), or
                `info` (heads-up only, does not mark the session as needing attention).
            question: Optional specific question or decision needed from the user.
            options: Optional list of 2-4 short suggested answers shown as one-click
                reply buttons in Pcode.app.
        """
        if _is_side(ctx):
            raise ToolFailed("Only the main conversation can notify the user.")
        clean_message = " ".join(message.split())
        if not clean_message:
            raise ModelRetry(
                "Provide a concise one-line `message` explaining why you're notifying the user."
            )
        session_id = base_conversation(getattr(ctx, "conversation_id", None)) or ""

        def _publish() -> notif.SessionNotification:
            title = _session_title(session_dir, session_id)
            return notif.publish(
                session_dir=session_dir,
                session_id=session_id,
                kind=kind,
                message=clean_message,
                question=question,
                options=options,
                workspace=workspace,
                title=title,
            )

        try:
            event = await asyncio.to_thread(_publish)
        except (OSError, ValueError) as error:
            raise ModelRetry(f"Could not send notification: {error}") from None

        label = event.kind.capitalize()
        line = f"{label}: {event.message}"
        if event.question:
            line += f" — {event.question}"
        level = "warning" if event.kind in ("blocked", "incomplete") else "info"
        pcode.ui.notify(line, level)
        if event.kind == "info":
            return f"Sent info notification: {event.message}"
        return (
            f"Notified user ({event.kind}): {event.message}. "
            "Wrap up your turn briefly so the user can respond."
        )

    pcode.add_capability(
        Capability(
            id=pcode.id,
            tools=[Tool(notify_user, takes_ctx=True)],
            instructions=INSTRUCTIONS,
        )
    )

    @pcode.hooks.on.before_run
    async def clear_prior_attention(ctx: RunContext) -> None:
        if _is_side(ctx):
            return
        session_id = base_conversation(getattr(ctx, "conversation_id", None)) or ""
        if session_id:
            await asyncio.to_thread(notif.clear_attention, session_dir, session_id)
