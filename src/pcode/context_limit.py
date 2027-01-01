"""How much context a session may fill before older messages are summarized.

The limit is automatic compaction's cap. New sessions take the saved default
(`autocompact` and `autocompact_tokens`); a session can have one of its own, kept
in its manifest. `/autocompact` changes the default, Pcode.app's context card
either. When and how compaction runs is `pcode.compaction`.
"""

from __future__ import annotations

from contextlib import suppress
from typing import TYPE_CHECKING, NamedTuple

from pcode.preferences import (
    MIN_AUTO_COMPACT_TOKENS,
    SETTINGS,
    from_project,
    load_preferences,
    load_user_preferences,
    parse_token_count,
)

if TYPE_CHECKING:
    from pathlib import Path

    from pcode.controller import SessionController

# What the default is saved as.
KEYS = ("autocompact", "autocompact_tokens")


class SavedLimit(NamedTuple):
    """The saved default: whether compaction is on, and its cap if one is set."""

    enabled: bool
    tokens: int | None


def default_limit(workspace: Path | None = None) -> SavedLimit:
    preferences = load_preferences(workspace=workspace)
    tokens = preferences.get("autocompact_tokens")
    return SavedLimit(
        preferences.get("autocompact", SETTINGS["autocompact"].default) == "on",
        parse_token_count(tokens) if tokens else None,
    )


def new_session_limit(window: int, default: SavedLimit) -> int:
    """What a new session gets on a model with this `window`."""
    from pcode.compaction import DEFAULT_COMPACT_AT

    return min((default.tokens or DEFAULT_COMPACT_AT) if default.enabled else window, window)


class LimitedContext:
    """The limit as a session's runtime holds it, read before each model request."""

    # This session's own limit; None follows the default.
    context_limit: int | None
    auto_compact: bool
    # Tokens at which to compact even when the window has more room; None
    # leaves the threshold to the model's window.
    auto_compact_limit: int | None

    def set_context_limit(self, tokens: int | None) -> None:
        """Compact at `tokens` in this session only; None follows the saved default."""
        default = default_limit()
        self.context_limit = tokens
        self.auto_compact = tokens is not None or default.enabled
        self.auto_compact_limit = default.tokens if tokens is None else tokens


class ContextLimitCalls:
    """What an attached client may call on its host about the limit."""

    def set_context_limit(self, tokens: int | None) -> None:
        self.host.controller.context_limit.set(tokens)
        self.host.push_state()

    def set_context_limit_default(self, tokens: int) -> None:
        self.host.controller.context_limit.set_default(tokens)
        self.host.push_state()

    def restore_context_limit_default(self, saved: dict[str, str]) -> None:
        self.host.controller.context_limit.restore_default(saved)
        self.host.push_state()


class ContextLimit:
    """Reads and changes the limit for one session's controller."""

    def __init__(self, controller: SessionController) -> None:
        self.controller = controller

    @property
    def runtime(self):
        return self.controller.runtime

    def command(self, argument: str) -> None:
        """`/autocompact`: `on`/`off` toggle; `200k` caps when it fires; `auto` drops the cap."""
        controller = self.controller
        if not controller.model or not hasattr(self.runtime, "auto_compact"):
            raise ValueError("/autocompact requires a live model session.")
        argument = argument.lower()
        # Allowed mid-turn: AutoCompaction reads both settings before each request.
        if argument:
            from pcode.compaction import effective_window

            limit = None if argument in {"on", "off", "auto"} else parse_token_count(argument)
            enabling = argument == "on" or limit is not None
            if enabling and effective_window(self.runtime.agent.model) is None:
                raise ValueError(
                    "Unknown context window. Set PCODE_CONTEXT_WINDOW to the deployment's "
                    "token limit before enabling automatic compaction."
                )
            # The command changes the default, which this session follows again.
            if getattr(self.runtime, "context_limit", None) is not None:
                self.runtime.set_context_limit(None)
                self._record()
            if argument == "auto":
                self.runtime.auto_compact_limit = None
                controller.forget_defaults("autocompact_tokens")
            elif limit is not None:
                self.runtime.auto_compact_limit = limit
                controller.persist_defaults(autocompact_tokens=str(limit))
            if enabling:
                # Setting a cap means you want compaction, so it also turns it on.
                self.runtime.auto_compact = True
                controller.persist_defaults(autocompact="on")
            elif argument == "off":
                self.runtime.auto_compact = False
                controller.persist_defaults(autocompact="off")
            controller._persist_session_context()
        controller.view.flash(
            f"Automatic compaction: {self.describe()}. Usage: /autocompact on|off|200k|auto"
        )

    def set(self, tokens: int | None) -> None:
        """Compact this session at `tokens`, leaving the default alone; None follows it.

        Kept also while the model's window isn't known, which a host just started may
        still be asking for.
        """
        if not hasattr(self.runtime, "set_context_limit") or self.controller.startup_pending:
            return
        self.runtime.set_context_limit(None if tokens is None else parse_token_count(str(tokens)))
        self._record()
        self.controller._persist_session_context()
        self.controller.view.session_changed()

    def set_default(self, tokens: int) -> None:
        """Save the limit new sessions start with, leaving this one alone."""
        limit = parse_token_count(str(tokens))
        self.controller.persist_defaults(autocompact="on", autocompact_tokens=str(limit))
        self.controller.view.session_changed()

    def restore_default(self, saved: dict[str, str]) -> None:
        """Undo `set_default`: `saved` is `state`'s `saved_default` from before it."""
        kept = {key: str(saved[key]) for key in KEYS if key in saved}
        for key, value in kept.items():
            SETTINGS[key].validate(key, value)
        if missing := [key for key in KEYS if key not in kept]:
            self.controller.forget_defaults(*missing)
        if kept:
            self.controller.persist_defaults(**kept)
        self.controller.view.session_changed()

    def _record(self) -> None:
        """Keep the session's own limit in its manifest now, so a restart before a turn has it."""
        tokens = self.runtime.context_limit
        session = getattr(self.runtime, "session", None)
        if session is None or session.info.context_limit == tokens:
            return
        session.info.context_limit = tokens
        with suppress(OSError):
            session.save_info(touch=False)

    def state(self) -> dict | None:
        """The session's limit and what it can be set to; None while it can't be."""
        model = getattr(getattr(self.runtime, "agent", None), "model", None)
        if (
            model is None
            or not hasattr(self.runtime, "set_context_limit")
            or self.controller.startup_pending
            or self.controller.startup_error is not None
        ):
            return None
        # Not before the check above: the runtime's thread imports Harness while starting,
        # and Pydantic AI fails if another thread registers Harness's classes meanwhile.
        from pcode.compaction import CompactionError, effective_window

        try:
            window = effective_window(model)
        except CompactionError:
            return None
        if window is None or window <= MIN_AUTO_COMPACT_TOKENS:
            return None
        saved = load_user_preferences()
        return {
            "limit": min(self.cap() or window, window),
            "minimum": MIN_AUTO_COMPACT_TOKENS,
            "maximum": window,
            # Whether the session has a limit of its own instead of the default's.
            "own": self.runtime.context_limit is not None,
            # The user's own settings, for `restore_default` to put back.
            "saved_default": {key: saved[key] for key in KEYS if key in saved},
            # The project's settings decide for new sessions here, whatever the user saves.
            "project_default": any(from_project(key) for key in KEYS),
            # What a new session on this model gets.
            "default_limit": new_session_limit(window, default_limit()),
        }

    def cap(self) -> int | None:
        """The token cap automatic compaction honors right now, if any."""
        if not getattr(self.runtime, "auto_compact", False):
            return None
        from pcode.compaction import DEFAULT_COMPACT_AT

        return getattr(self.runtime, "auto_compact_limit", None) or DEFAULT_COMPACT_AT

    def describe(self) -> str:
        from pcode.context_usage import compact_tokens

        if not getattr(self.runtime, "auto_compact", False):
            return "off"
        cap = getattr(self.runtime, "auto_compact_limit", None)
        return f"on at {compact_tokens(cap)}" if cap else "on (auto threshold)"
