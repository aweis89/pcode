"""A saved session's name and title: `/rename`, and the title asked for beside the first turn.

`SessionNames` is a collaborator of `SessionController`, which holds one as
`controller.names`. It owns the requests running in the background and decides
when to ask; what is asked, and how an answer is cleaned, is in
`pcode.session_naming`.
"""

from __future__ import annotations

import asyncio
from typing import TYPE_CHECKING

from pcode.aside import SideTarget
from pcode.preferences import SETTINGS, load_preferences

if TYPE_CHECKING:
    from pcode.controller import SessionController


class SessionNames:
    """Names a session when asked (`/rename`), and titles it once on its own."""

    def __init__(self, controller: SessionController) -> None:
        self.controller = controller
        # Titling a session beside its first turn (`session_naming`): the running
        # request, and the sessions asked already while open, so a failure is
        # not retried on every turn. Opening a session (/new, /resume) clears it.
        self.naming_task: asyncio.Task | None = None
        self._naming_tried: set[str] = set()
        # A bare /rename asking the conversation's model for a name.
        self.rename_task: asyncio.Task | None = None

    @property
    def view(self):
        return self.controller.view

    @property
    def runtime(self):
        return self.controller.runtime

    def rename(self, argument: str) -> None:
        """Name the saved session, so /resume can list and find it by that name.

        Bare, the conversation's own model is asked for a name in the background.
        """
        session = getattr(self.runtime, "session", None)
        if session is None:
            raise ValueError("Nothing is saved yet; /rename works after the first prompt.")
        from pcode.tool_display import plain

        # One line, no control characters, and short enough for a list row.
        name = plain(" ".join(plain(argument, None).split()), 80)
        if not name:
            self.start_rename(session)
            return
        # A name typed now wins over one still being asked for.
        self.cancel_rename()
        self._save_name(session, None if name == "-" else name)
        self.view.flash(f"Session named: {name}" if name != "-" else "Session name cleared.")

    def _save_name(self, session, name: str | None) -> None:
        session.info.name = name
        try:
            # A name is not activity: the session keeps its place and date in /resume.
            session.save_info(touch=False)
        except OSError as error:
            raise ValueError(f"Could not save the name: {error}") from error
        self.view.session_changed()

    def start_rename(self, session) -> None:
        """Ask the conversation's model to name `session`, beside whatever is running.

        In a task, not awaited: a command holds queued prompts back until it
        returns, and the answer can take as long as a model request does.
        """
        if not self.controller.model:
            raise ValueError("No model to ask for a name. Usage: /rename NAME")
        if self.controller.startup_pending or self.controller.startup_error is not None:
            raise ValueError("The model can name this once the agent has started; /rename NAME")
        runtime = self.runtime
        # Mid-turn, the request in flight counts: it is what a side question sees.
        if not (getattr(runtime, "history", None) or getattr(runtime, "context_history", None)):
            raise ValueError("Nothing to name yet. Usage: /rename NAME")
        if self.rename_task is not None and not self.rename_task.done():
            self.view.flash("Already asking the model for a name.")
            return
        self.rename_task = asyncio.create_task(self._suggest_name(session))
        self.view.flash("Asking the model for a name…")

    async def _suggest_name(self, session) -> None:
        from pcode.aside import ASIDE_TIMEOUT_SECONDS, retire_reply
        from pcode.diagnostics import provider_context
        from pcode.error_report import error_message
        from pcode.session_naming import RENAME_REQUEST, clean_title

        try:
            # A side question's deadline: a stalled provider must not hold off
            # every later /rename, and a host's idle stop, for good.
            async with asyncio.timeout(ASIDE_TIMEOUT_SECONDS):
                options = await self.controller.session_model.target_options(SideTarget())
                # Sent as it is: the side question framing would ask for an answer.
                reply = await self.runtime.aside(
                    RENAME_REQUEST, framing=str, headless=True, **options
                )
        except Exception as error:  # noqa: BLE001 - nobody else is waiting to report it.
            # The warning is redacted as a turn's is, so the frames go where a turn's do.
            ctx_model = self.controller.session_model.requested
            session.record_error(
                error,
                run_id="rename",
                provider_context=provider_context(ctx_model) if ctx_model is not None else None,
                detail="Session name request (/rename)",
            )
            reason = (
                f"no answer within {ASIDE_TIMEOUT_SECONDS}s"
                if isinstance(error, TimeoutError)
                else error_message(error)
            )
            self.view.warning(f"Could not name the session: {reason}")
            return
        retire_reply(reply)
        name = clean_title(reply.answer)
        if not name:
            self.view.warning("Could not name the session: the model gave no name.")
            return
        # /new and /resume cancel this; anything else that swapped it is not ours.
        if getattr(self.runtime, "session", None) is not session:
            return
        try:
            self._save_name(session, name)
        except ValueError as error:
            self.view.warning(str(error))
            return
        self.view.flash(f"Session named: {name}")
        self.view.redraw()

    def cancel_rename(self) -> bool:
        """Stop a bare /rename's request; whether one was running."""
        task = self.rename_task
        if task is None or task.done():
            return False
        task.cancel()
        return True

    def cancel_background_rename(self) -> bool:
        """Ctrl+C with no turn running: a bare /rename's request is what is left to stop."""
        if stopped := self.cancel_rename():
            self.view.flash("Stopped asking the model for a name.")
        return stopped

    def start_naming(self, prompt: str | None = None) -> None:
        """Ask for a title in the background, once, for a saved session that has none.

        `prompt` is the session's first prompt when the caller has it; without
        one it is read from the journal. A fork waits for a prompt of its own.
        """
        from pcode.models import runs_own_loop

        session = getattr(self.runtime, "session", None)
        source_title = ""
        if session is not None and session.info.title_from_source:
            if session.info.name or not (prompt and prompt.strip()):
                return
            source_title = self._leave_source_title(session, prompt)
        # Antigravity titles its own session (`AgentRuntime.title_notice`).
        if session is None or not self.controller.model or runs_own_loop(self.controller.model):
            return
        info = session.info
        if info.name or (info.title and not info.title_prompt) or info.id in self._naming_tried:
            return
        prompt = info.title_prompt or prompt
        if self.naming_task is not None and not self.naming_task.done():
            return
        setting = SETTINGS["session_naming"]
        if load_preferences().get("session_naming", setting.default) != "on":
            return
        self._naming_tried.add(info.id)
        self.naming_task = asyncio.create_task(
            self._name_session(session, self.controller.model, prompt, source_title)
        )

    def _leave_source_title(self, session, prompt: str) -> str:
        """Call a fork by its own first prompt, until a title comes; returns the source's.

        Without this it falls back to the conversation's first prompt, which is the source's.
        """
        from pcode.session_naming import PROMPT_CHARS, prompt_title

        source_title = session.info.title or ""
        session.info.title = prompt_title(prompt)
        session.info.title_from_source = False
        session.info.title_prompt = prompt.strip()[:PROMPT_CHARS]
        try:
            session.save_info(touch=False)
        except OSError:
            pass  # Saved with the turn; a title is never worth an error.
        self.view.session_changed()
        return source_title

    def apply_provider_title(self, title: str) -> None:
        """Save a session title pushed by the model itself (`session_info_update`)."""
        from pcode.session_naming import clean_title

        session = getattr(self.runtime, "session", None)
        if session is None or session.info.name or session.info.title_from_source:
            return
        if session.info.title and not session.info.title_prompt:
            return
        setting = SETTINGS["session_naming"]
        if load_preferences().get("session_naming", setting.default) != "on":
            return
        cleaned = clean_title(title)
        if not cleaned:
            return
        session.info.title = cleaned
        session.info.title_prompt = None
        try:
            session.save_info(touch=False)
        except OSError:
            return
        self.view.session_changed()
        self.view.redraw()

    async def _name_session(
        self, session, model: str, prompt: str | None, source_title: str = ""
    ) -> None:
        import logging

        from pcode.session_naming import suggest_title
        from pcode.sessions import session_turns

        try:
            if not (prompt and prompt.strip()):
                turns = await asyncio.to_thread(
                    session_turns, session.info, session.directory.parent
                )
                prompt = next(
                    (turn.prompt for turn in turns or () if turn.prompt.strip() and not turn.side),
                    "",
                )
            if not prompt:
                return
            forked = {"source_title": source_title} if source_title else {}
            title = await suggest_title(
                model, prompt, workspace=self.controller.workspace, **forked
            )
        except Exception as error:  # noqa: BLE001 - a title is never worth an error.
            logging.getLogger(__name__).debug("session title failed: %s", error)
            return
        # Renamed meanwhile. /new and /resume cancel this, so the session is still open.
        if not title or session.info.name or getattr(self.runtime, "session", None) is not session:
            return
        session.info.title = title
        session.info.title_prompt = None
        try:
            session.save_info(touch=False)
        except OSError:
            return
        self.view.session_changed()
        self.view.redraw()

    def cancel_naming(self) -> None:
        """Another conversation is opening: its title and name requests go.

        Its title may be asked again; a name only when /rename asks.
        """
        if self.naming_task is not None and not self.naming_task.done():
            self.naming_task.cancel()
        self.cancel_rename()
        self._naming_tried.clear()
        if hasattr(self.runtime, "title_notice"):
            self.runtime.title_notice = lambda title: None

    def naming(self) -> bool:
        """Whether a title or name is being asked for."""
        return any(
            task is not None and not task.done() for task in (self.naming_task, self.rename_task)
        )

    async def stop_naming(self) -> None:
        """Cancel title and name requests and wait them out, before provider processes stop."""
        tasks = [task for task in (self.naming_task, self.rename_task) if task is not None]
        self.cancel_naming()
        await asyncio.gather(*tasks, return_exceptions=True)
