"""Agent tools for asking the user something and for getting their attention.

`ask_user` puts one to four questions with pickable answers in front of the user;
`notify_user` says the agent is blocked or could not finish. Neither blocks: they
write a per-session `attention.json` and a live event file, which Pcode.app shows
as a question card (in the session, and floating over any app), an in-app toast or
a macOS notification. The answer arrives as the user's next message, so it works
minutes or days later and across restarts. Starting the next turn in the session
clears the flag.
"""

from __future__ import annotations

import asyncio
from typing import Literal

from pydantic import BaseModel, Field
from pydantic_ai import ModelRetry, RunContext, Tool
from pydantic_ai.capabilities import Capability
from pydantic_ai.exceptions import ToolFailed

from pcode import notifications as notif
from pcode.conversation_ids import base_conversation

DESCRIPTION = (
    "Notify the user (desktop/in-app toast and Inbox attention flag) when blocked or "
    "unable to finish."
)

ASK_INSTRUCTIONS = """\
When only the user can settle something, ask with `ask_user` instead of leaving the \
question in prose: it reaches them in any app and they answer in a click. Don't ask \
what you can find out or safely default."""

INSTRUCTIONS = """\
Know when to file a Backlog task vs notify the user:
- Unrelated bugs, follow-up cleanups, or side discoveries that do not block the \
current task: file them with `task_create` (Backlog) and keep going — do not \
call `notify_user`.
- When you cannot finish the task asked of you, cannot satisfy a rule in \
`AGENTS.md` (e.g. could not merge, push, or run required checks), or hit a blocker: \
call `notify_user`:
  - `kind="blocked"`: hit an external wall (missing credentials, permissions, \
broken environment).
  - `kind="incomplete"`: finished part of the request or could not satisfy a \
project rule.
  - `kind="info"`: notable heads-up that does not require action.
- For a decision, preference, or answer, call `ask_user` instead.
Do not call `notify_user` for routine completed work."""


class Option(BaseModel):
    label: str = Field(description="The answer, 1-6 words")
    description: str = Field("", description="What picking it means, or its trade-off")
    recommended: bool = False


class Question(BaseModel):
    question: str
    header: str = Field("", description="1-2 word topic, shown as the step's name")
    options: list[Option] = Field([], description="2-4 distinct answers, best first")
    multi_select: bool = False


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


def _question_text(questions: tuple[notif.AskedQuestion, ...]) -> str:
    """The questions as a terminal shows them, where the reply is typed."""
    lines: list[str] = []
    for asked in questions:
        several = " (pick any that apply)" if asked.multi_select else ""
        lines.append(f"Question: {asked.question}{several}")
        for number, option in enumerate(asked.options, 1):
            detail = f" — {option.description}" if option.description else ""
            star = " (recommended)" if option.recommended else ""
            lines.append(f"  {number}. {option.label}{star}{detail}")
    return "\n".join(lines)


def setup(pcode) -> None:
    if pcode.is_worker:
        return
    pcode.bridge_to_acp = True
    workspace = str(pcode.workspace)
    session_dir = pcode.session_dir

    async def ask_user(ctx: RunContext, questions: list[Question], context: str = "") -> str:
        """Ask the user 1-4 questions with answers to pick from.

        They can always type their own answer, so don't add an "Other" option. Returns
        at once: the answer comes as the user's next message.

        Args:
            questions: Related questions, asked together.
            context: One line on why you're asking, for someone not following the session.
        """
        if _is_side(ctx):
            raise ToolFailed("Only the main conversation can ask the user.")
        if len(questions) > notif.MAX_QUESTIONS:
            raise ModelRetry(f"Ask at most {notif.MAX_QUESTIONS} questions at once.")
        asked = notif.clean_questions([question.model_dump() for question in questions])
        if not asked or len(asked) < len(questions):
            raise ModelRetry("Every question needs its text in `question`.")
        session_id = base_conversation(getattr(ctx, "conversation_id", None)) or ""
        # A session has one card. Replacing it would throw away a half-given answer.
        if await asyncio.to_thread(notif.has_open_question, session_dir, session_id):
            raise ToolFailed(
                "Not asked: the user hasn't answered your earlier question, and it is still in "
                "front of them. Carry on with work that doesn't depend on it, or end your turn."
            )
        only = asked[0] if len(asked) == 1 else None
        topics = ", ".join(item.header or item.question for item in asked)

        def _publish() -> None:
            notif.publish(
                session_dir=session_dir,
                session_id=session_id,
                kind="question",
                message=context.strip() or (only.question if only else topics),
                question=only.question if only else "",
                # One button can't say which of several picks were meant.
                options=[o.label for o in only.options] if only and not only.multi_select else None,
                workspace=workspace,
                title=_session_title(session_dir, session_id),
                questions=asked,
            )

        try:
            await asyncio.to_thread(_publish)
        except (OSError, ValueError) as error:
            raise ModelRetry(f"Could not ask the user: {error}") from None
        pcode.ui.notify(_question_text(asked), "info")
        return (
            "Asked. If other work doesn't depend on the answer, carry on with it. Otherwise "
            "end your turn now with a sentence or two on where things stand and what you "
            "asked; the user already sees the options, so don't list them again."
        )

    async def notify_user(
        ctx: RunContext,
        message: str,
        kind: Literal["blocked", "incomplete", "info"] = "blocked",
        question: str = "",
        options: list[str] | None = None,
    ) -> str:
        """Notify the user when you are blocked or couldn't finish cleanly.

        Non-blocking: records the attention flag, delivers a desktop or in-app
        notification, and lets you wrap up your turn cleanly so the user can reply.

        Args:
            message: Concise one-line summary shown in the notification, sidebar, and Inbox.
            kind: `blocked` (external blocker),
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

        if kind != "info" and await asyncio.to_thread(
            notif.has_open_question, session_dir, session_id
        ):
            raise ToolFailed(
                "Not sent: your question is still waiting for the user, which already marks this "
                "session as needing them. Say this in your reply instead."
            )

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

    # Always loaded: a model that has to go looking for it asks in prose instead.
    pcode.add_capability(
        Capability(
            id=f"{pcode.id}.ask",
            tools=[Tool(ask_user, takes_ctx=True)],
            instructions=ASK_INSTRUCTIONS,
        )
    )
    pcode.add_capability(
        Capability(
            id=pcode.id,
            tools=[Tool(notify_user, takes_ctx=True)],
            instructions=INSTRUCTIONS,
            description=DESCRIPTION,
            defer_loading=not pcode.is_conductor,
        )
    )
